//! Streaming, multi-turn chat surface for the Apx15B iOS app.
//!
//! `apxrun_report` runs one greedy completion to completion and writes a
//! report. A chat UI needs the opposite shape: a model held open across turns,
//! a turn that publishes each token as it is decoded, and the conversation kept
//! here so the app never re-derives the chat template.
//!
//! The prompt is the checkpoint's own template, and the decode loop is apxinf's
//! shared generation driver, so the app and the serving path agree on sampling,
//! EOS and sequence limits by construction.
//!
//! One `ApxChat` is owned by one thread. The app calls in from a single serial
//! queue; nothing here is synchronized because a Metal stream is not shareable
//! anyway.

use std::ffi::{c_char, c_void, CStr, CString};
use std::os::raw::c_int;
use std::time::Instant;

use apxinf_core::Device;
use apxinf_model::llm_trait::LlmInput;
use apxinf_model::{AutoModel, GenerationCancellation, GenerationOptions, LoadOptions, LoadedModel};
use apxinf_tokenizer::{ChatMessage, Tokenizer};

use crate::capture;

#[path = "plan.rs"]
mod plan;

/// `on_piece(text_so_far, done, ctx)`.
///
/// `text_so_far` is the whole reply decoded so far, not a delta, so the caller
/// assigns it to the bubble instead of concatenating. Re-decoding the growing
/// token list sidesteps the multi-byte UTF-8 boundaries a per-token delta
/// cannot be sliced on.
pub type PieceFn = Option<extern "C" fn(*const c_char, c_int, *mut c_void)>;

/// `<|im_end|>`, the end of an assistant turn. The checkpoint's
/// `generation_config.json` stops on `</s>` (1) and this.
const IM_END: &str = "<|im_end|>";

/// What the open spent and placed. Times are seconds, sizes are bytes.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ApxOpenInfo {
    pub tokenizer_seconds: f64,
    pub load_seconds: f64,
    pub file_bytes: f64,
    /// The engine loader's counters. Both are -1 when the loader printed no
    /// mapping line, which is the case for every checkpoint but the MoE GGUF.
    pub mapped_bytes: f64,
    pub copied_bytes: f64,
}

/// A stop request shared between the thread that draws it and the thread that
/// runs the turn. Either side may signal at any time. The engine's handle stays
/// cancelled once signalled, so one `ApxStop` serves one turn.
pub struct ApxStop(GenerationCancellation);

pub struct ApxChat {
    tokenizer: Tokenizer,
    model: LoadedModel,
    history: Vec<ChatMessage>,
    eos: Vec<u32>,
    /// Rendered into the template's `enable_thinking`. Reasoning is on by
    /// default because that is what the checkpoint ships with; a pelican
    /// drawing spends the whole budget thinking otherwise.
    thinking: bool,
    stream_interval: std::time::Duration,
    /// Where the last turn began in `history` and the text that opened it, so a
    /// re-roll can replay that text against exactly the context the first attempt
    /// saw rather than against its own reply.
    last_turn_start: usize,
    last_user: Option<String>,
    /// The last turn: generated tokens, wall clock, and time to the first one.
    stats: ApxChatStats,
    /// The last turn's prompt ids and the ids it generated, in order.
    last_prompt: Vec<u32>,
    last_tokens: Vec<u32>,
    /// The thread that opened this chat. MLX streams are per-thread, so the
    /// weights' stream only exists there; using the chat anywhere else fails
    /// inside the model with a message about the stream rather than the thread.
    owner: std::thread::ThreadId,
    error: Option<CString>,
}

/// What the last turn cost. `first_token_seconds` is -1 when nothing was produced.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ApxChatStats {
    pub tokens: i32,
    pub seconds: f64,
    pub first_token_seconds: f64,
}

fn cstr(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

fn emit(cb: PieceFn, ctx: *mut c_void, text: &str, done: bool) {
    if let Some(f) = cb {
        if let Ok(c) = CString::new(text) {
            f(c.as_ptr(), done as c_int, ctx);
        }
    }
}

impl ApxChat {
    /// `open`, plus where the time went and what the loader placed. The model
    /// load runs with the loader's stderr captured, which is where its mapping
    /// line goes; the capture is kept on this thread for the caller to read.
    pub fn open_timed(model_path: &str, tokenizer_path: &str) -> Result<(Self, ApxOpenInfo), String> {
        let started = Instant::now();
        crate::metal_qwen35::register();
        let tokenizer = Tokenizer::from_file(tokenizer_path).map_err(|e| e.to_string())?;
        let tokenizer_seconds = started.elapsed().as_secs_f64();
        if !tokenizer.has_chat_template() {
            return Err(format!(
                "no chat template: tokenizer_config.json and chat_template.jinja both carry it, \
                 and neither is next to {tokenizer_path}"
            ));
        }
        // The checkpoint's generation_config.json stops on </s> and <|im_end|>.
        // Only the first is `eos_token_id`; missing the second runs the turn on
        // past its end into the next one.
        let mut eos: Vec<u32> = tokenizer.eos_token_id().into_iter().collect();
        if let Some(id) = tokenizer.token_to_id(IM_END) {
            if !eos.contains(&id) {
                eos.push(id);
            }
        }
        let options = LoadOptions {
            model_name: Self::family_name(model_path),
            ..LoadOptions::default()
        };
        let load = Instant::now();
        // Only the quantized LFM checkpoint uses native Q4 projections.
        // The loader reads this synchronously on the serial engine thread.
        let q4 = model_path.trim_end_matches('/').rsplit('/').next()
            .is_some_and(|s| s.eq_ignore_ascii_case("lfm3-1.7b-mlx-4bit"))
            .then(|| crate::arms::Scoped::set("APXINF_LFM3_4BIT", "1"));
        let (loaded, printed) =
            capture::capture(|| AutoModel::load_model(Device::Metal(0), model_path, &options));
        drop(q4);
        let load_seconds = load.elapsed().as_secs_f64();
        capture::remember_mapping_line(printed.as_deref());
        let model = loaded.map_err(|e| e.to_string())?;
        let info = ApxOpenInfo {
            tokenizer_seconds,
            load_seconds,
            file_bytes: Self::weight_bytes(model_path),
            mapped_bytes: -1.0,
            copied_bytes: -1.0,
        };
        let info = match printed.as_deref().and_then(capture::mapping_line) {
            Some((mapped, copied)) => ApxOpenInfo { mapped_bytes: mapped, copied_bytes: copied, ..info },
            None => info,
        };
        Ok((
            Self {
                tokenizer,
                model,
                history: Vec::new(),
                eos,
                thinking: true,
                stream_interval: std::time::Duration::ZERO,
                last_turn_start: 0,
                last_user: None,
                stats: ApxChatStats::default(),
                last_prompt: Vec::new(),
                last_tokens: Vec::new(),
                owner: std::thread::current().id(),
                error: None,
            },
            info,
        ))
    }

    fn weight_bytes(path: &str) -> f64 {
        if let Ok(files) = std::fs::read_dir(path) {
            files.flatten()
                .filter(|file| file.path().extension().is_some_and(|ext| ext == "safetensors"))
                .filter_map(|file| file.metadata().ok())
                .map(|meta| meta.len() as f64)
                .sum()
        } else {
            std::fs::metadata(path).map(|meta| meta.len() as f64).unwrap_or(-1.0)
        }
    }

    /// The family to load a checkpoint as, or `None` to let `AutoModel` read
    /// `config.json:model_type`.
    ///
    /// Two checkpoints cannot be told apart by their config. A `.gguf` carries no
    /// `config.json` at all, and the MoE module is the only GGUF reader in the crate, so
    /// it is named. MiniCPM5-2B calls itself `llama`, which would select the generic
    /// Llama loader and fail on Metal; its module asks to be named `metal_minicpm5` for
    /// exactly that reason. `APX15B_FAMILY` names a third one for a checkpoint whose
    /// `model_type` the registry does not carry.
    fn family_name(model_path: &str) -> Option<String> {
        if model_path.ends_with(".gguf") {
            return Some("metal_minicpm5_moe".to_string());
        }
        if model_path.trim_end_matches('/')
            .rsplit('/')
            .next()
            .is_some_and(|name| name.to_ascii_lowercase().starts_with("minicpm5-2b"))
        {
            return Some("metal_minicpm5".to_string());
        }
        std::env::var("APX15B_FAMILY").ok().filter(|name| !name.is_empty())
    }

    pub fn set_thinking(&mut self, on: bool) {
        self.thinking = on;
    }

    pub fn reset(&mut self) {
        self.history.clear();
        self.last_user = None;
        self.last_turn_start = 0;
        self.error = None;
    }

    pub fn stats(&self) -> ApxChatStats {
        self.stats
    }

    pub fn turns(&self) -> usize {
        self.history.len() / 2
    }

    pub(crate) fn last_prompt(&self) -> &[u32] {
        &self.last_prompt
    }

    pub(crate) fn last_tokens(&self) -> &[u32] {
        &self.last_tokens
    }

    pub(crate) fn model_mut(&mut self) -> &mut LoadedModel {
        &mut self.model
    }

    pub(crate) fn set_error(&mut self, message: &str) {
        self.error = CString::new(message).ok();
    }

    pub(crate) fn owns_current_thread(&self) -> bool {
        std::thread::current().id() == self.owner
    }

    /// Renders the whole conversation, then streams the assistant reply.
    pub fn turn(
        &mut self,
        user: String,
        max_tokens: i32,
        stop: Option<&ApxStop>,
        cb: PieceFn,
        ctx: *mut c_void,
    ) -> Result<(), String> {
        // Without this the model reports it instead, as a missing GPU stream, which
        // names neither the thread nor the cure.
        if std::thread::current().id() != self.owner {
            return Err(format!(
                "ApxChat belongs to the thread that opened it ({:?}); this call came from {:?}. \
                 MLX streams are per-thread, so a chat must be opened and driven on one thread",
                self.owner,
                std::thread::current().id()
            ));
        }
        self.last_turn_start = self.history.len();
        self.last_user = Some(user.clone());
        self.history.push(ChatMessage::user(user));
        let mut options = serde_json::Map::new();
        if !self.thinking {
            options.insert("enable_thinking".into(), serde_json::Value::Bool(false));
        }
        let prompt = self
            .tokenizer
            .apply_chat_template_with_options(&self.history, &options)
            .map_err(|e| e.to_string())?;
        let ids = self.tokenizer.encode(&prompt).map_err(|e| e.to_string())?;

        let options = self.generation_options(max_tokens);
        let started = Instant::now();
        let (generated, reply, first) = {
            let Self {
                tokenizer,
                model,
                ..
            } = self;
            let mut produced = Vec::new();
            let mut visible = None;
            let mut last_publish: Option<Instant> = None;
            let interval = self.stream_interval;
            let mut first: Option<f64> = None;
            let on_token = |token: apxinf_model::GeneratedToken| {
                if first.is_none() {
                    first = Some(started.elapsed().as_secs_f64());
                }
                if let Some(callback) = cb {
                    produced.push(token.token_id);
                    if !interval.is_zero() && last_publish.is_some_and(|t| t.elapsed() < interval) {
                        // Count the token without decoding an invisible full snapshot.
                        callback(std::ptr::null(), 0, ctx);
                        return;
                    }
                    let so_far = tokenizer.decode_with_options(&produced, true).unwrap_or_default();
                    emit(cb, ctx, &so_far, false);
                    last_publish = Some(Instant::now());
                    visible = Some((produced.len(), so_far));
                }
            };
            let output = match stop {
                Some(stop) => model.generate_streaming_cancellable(
                    LlmInput::text(&ids),
                    &options,
                    &stop.0,
                    on_token,
                ),
                None => model.generate_streaming_with_options(LlmInput::text(&ids), &options, on_token),
            }
            .map_err(|e| e.to_string())?;
            // Always flush the exact generated prefix, including a cancellation
            // between frames. Never use the last displayed frame as history.
            let generated = output.token_ids();
            let reply = match visible {
                Some((n, text)) if n == generated.len() && produced == generated => text,
                _ => tokenizer.decode_with_options(&generated, true).unwrap_or_default(),
            };
            (generated, reply, first.unwrap_or(-1.0))
        };
        // Published before the final call, because a caller reading the numbers back in
        // that call would otherwise race this write.
        self.stats = ApxChatStats {
            tokens: generated.len() as i32,
            seconds: started.elapsed().as_secs_f64(),
            first_token_seconds: first,
        };
        self.last_prompt = ids;
        self.last_tokens = generated;
        // The final call repeats the whole reply, so a caller that keeps only the last
        // piece still holds the finished turn when the stream ends.
        emit(cb, ctx, &reply, true);
        self.history.push(ChatMessage::assistant(reply));
        Ok(())
    }

    /// Replays the last user turn and replaces the reply it produced, optionally in
    /// different words. The history is cut back to where that turn began, so the model
    /// sees the context it saw the first time and not the reply being replaced.
    ///
    /// Drawing again needs the text to change. Selection cannot do it: the MLX backend
    /// implements greedy only and rejects temperature or top_p with "MLX sampling options
    /// beyond greedy" (`crates/apxinf-mlx/src/backend.rs`, `create_token_sampler`), so a
    /// second draw of the same prompt is the same picture byte for byte.
    pub fn reroll(
        &mut self,
        text: Option<String>,
        max_tokens: i32,
        stop: Option<&ApxStop>,
        cb: PieceFn,
        ctx: *mut c_void,
    ) -> Result<(), String> {
        let user = match text {
            Some(text) => text,
            None => self
                .last_user
                .clone()
                .ok_or_else(|| "没有可重画的一轮".to_string())?,
        };
        self.history.truncate(self.last_turn_start);
        self.turn(user, max_tokens, stop, cb, ctx)
    }

    /// One turn's decode settings: the caller's token limit over greedy selection, with
    /// the chat's own stop ids.
    fn generation_options(&self, max_tokens: i32) -> GenerationOptions {
        let max = max_tokens.max(0) as usize;
        let mut options = GenerationOptions::greedy(max, None);
        options.max_new_tokens = Some(max);
        options.eos_token_ids = Some(self.eos.clone());
        options
    }
}

/// Loads the model and returns a handle, or null. Call off the main thread; the
/// map is quick but the first Metal pipeline is not.
#[no_mangle]
pub extern "C" fn apx_chat_open(
    model_path: *const c_char,
    tokenizer_path: *const c_char,
) -> *mut ApxChat {
    open(model_path, tokenizer_path, std::ptr::null_mut())
}

/// `apx_chat_open` that also reports where the open spent its time and what the
/// loader placed. `info` may be null. On failure it is zeroed and null is
/// returned, with the reason in `apx_chat_error(NULL)`.
#[no_mangle]
pub extern "C" fn apx_chat_open_timed(
    model_path: *const c_char,
    tokenizer_path: *const c_char,
    info: *mut ApxOpenInfo,
) -> *mut ApxChat {
    open(model_path, tokenizer_path, info)
}

fn open(model_path: *const c_char, tokenizer_path: *const c_char, info: *mut ApxOpenInfo) -> *mut ApxChat {
    if !info.is_null() {
        unsafe { *info = ApxOpenInfo::default() };
    }
    let paths = cstr(model_path).and_then(|m| cstr(tokenizer_path).map(|t| (m, t)));
    let built = match paths {
        Ok((model_path, tokenizer_path)) => std::panic::catch_unwind(
            std::panic::AssertUnwindSafe(|| ApxChat::open_timed(&model_path, &tokenizer_path)),
        )
        .unwrap_or_else(|_| Err("panicked while loading".into())),
        Err(e) => Err(e),
    };
    match built {
        Ok((chat, opened)) => {
            if !info.is_null() {
                unsafe { *info = opened };
            }
            Box::into_raw(Box::new(chat))
        }
        Err(e) => {
            set_last_error(&e);
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub extern "C" fn apx_stop_new() -> *mut ApxStop {
    Box::into_raw(Box::new(ApxStop(GenerationCancellation::default())))
}

/// Asks the turn that holds this stop to end at its next token boundary. Safe
/// from any thread while a turn is running.
#[no_mangle]
pub extern "C" fn apx_stop_signal(stop: *mut ApxStop) {
    if let Some(stop) = unsafe { stop.as_ref() } {
        stop.0.cancel();
    }
}

#[no_mangle]
pub extern "C" fn apx_stop_free(stop: *mut ApxStop) {
    if !stop.is_null() {
        drop(unsafe { Box::from_raw(stop) });
    }
}

/// Streams the assistant reply for one user turn. Returns 0 on success.
#[no_mangle]
pub extern "C" fn apx_chat_send(
    chat: *mut ApxChat,
    user_text: *const c_char,
    max_tokens: i32,
    on_piece: PieceFn,
    ctx: *mut c_void,
) -> c_int {
    let Some(chat) = (unsafe { chat.as_mut() }) else {
        set_last_error("null chat");
        return 2;
    };
    let user = match cstr(user_text) {
        Ok(s) => s,
        Err(e) => {
            chat.error = CString::new(e).ok();
            return 2;
        }
    };
    guarded(chat, |chat| chat.turn(user, max_tokens, None, on_piece, ctx))
}

/// `apx_chat_send` that ends at the next token boundary once `stop` is
/// signalled. The reply is whatever was published, and the turn counts.
#[no_mangle]
pub extern "C" fn apx_chat_send_cancellable(
    chat: *mut ApxChat,
    stop: *mut ApxStop,
    user_text: *const c_char,
    max_tokens: i32,
    on_piece: PieceFn,
    ctx: *mut c_void,
) -> c_int {
    let Some(chat) = (unsafe { chat.as_mut() }) else {
        set_last_error("null chat");
        return 2;
    };
    let stop = unsafe { stop.as_ref() };
    let user = match cstr(user_text) {
        Ok(s) => s,
        Err(e) => {
            chat.error = CString::new(e).ok();
            return 2;
        }
    };
    guarded(chat, |chat| chat.turn(user, max_tokens, stop, on_piece, ctx))
}

/// Draws the last user turn again and replaces the reply it produced, in `user_text`
/// when that is not null. Returns 0 on success. Decoding stays greedy, so a re-roll of
/// the same words is the same picture; changing the words is what makes it a new draw.
#[no_mangle]
pub extern "C" fn apx_chat_reroll(
    chat: *mut ApxChat,
    user_text: *const c_char,
    max_tokens: i32,
    on_piece: PieceFn,
    ctx: *mut c_void,
) -> c_int {
    let Some(chat) = (unsafe { chat.as_mut() }) else {
        set_last_error("null chat");
        return 2;
    };
    let text = if user_text.is_null() {
        None
    } else {
        match cstr(user_text) {
            Ok(text) => Some(text),
            Err(e) => {
                chat.error = CString::new(e).ok();
                return 2;
            }
        }
    };
    if text.is_none() && chat.last_user.is_none() {
        chat.error = CString::new("没有可重画的一轮").ok();
        return 2;
    }
    guarded(chat, |chat| chat.reroll(text, max_tokens, None, on_piece, ctx))
}

/// `apx_chat_reroll` that ends at the next token boundary once `stop` is
/// signalled.
#[no_mangle]
pub extern "C" fn apx_chat_reroll_cancellable(
    chat: *mut ApxChat,
    stop: *mut ApxStop,
    user_text: *const c_char,
    max_tokens: i32,
    on_piece: PieceFn,
    ctx: *mut c_void,
) -> c_int {
    let Some(chat) = (unsafe { chat.as_mut() }) else {
        set_last_error("null chat");
        return 2;
    };
    let stop = unsafe { stop.as_ref() };
    let text = if user_text.is_null() {
        None
    } else {
        match cstr(user_text) {
            Ok(text) => Some(text),
            Err(e) => {
                chat.error = CString::new(e).ok();
                return 2;
            }
        }
    };
    if text.is_none() && chat.last_user.is_none() {
        chat.error = CString::new("没有可重画的一轮").ok();
        return 2;
    }
    guarded(chat, |chat| chat.reroll(text, max_tokens, stop, on_piece, ctx))
}

/// Runs one engine call, so a panic surfaces as this chat's error string instead of
/// unwinding into the caller's Objective-C frame.
fn guarded(chat: &mut ApxChat, call: impl FnOnce(&mut ApxChat) -> Result<(), String>) -> c_int {
    // A failed template, context-limit check or decode must not leave a
    // dangling user turn or destroy the previous answer during a re-roll.
    let start = chat.last_turn_start;
    let previous = chat.last_user.clone();
    let tail = chat.history[start..].to_vec();
    let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| call(&mut *chat)))
        .unwrap_or_else(|_| Err("panicked during the turn".into()));
    match done {
        Ok(()) => 0,
        Err(e) => {
            chat.history.truncate(start);
            chat.history.extend(tail);
            chat.last_turn_start = start;
            chat.last_user = previous;
            chat.error = CString::new(e).ok();
            1
        }
    }
}

/// Reasoning is on by default; a drawing prompt does better with it off.
#[no_mangle]
pub extern "C" fn apx_chat_set_thinking(chat: *mut ApxChat, on: c_int) {
    if let Some(chat) = unsafe { chat.as_mut() } {
        chat.set_thinking(on != 0);
    }
}

/// Opt in to periodic snapshots. Skipped tokens still deliver a null tick.
/// The first and final callbacks always carry text.
#[no_mangle]
pub extern "C" fn apx_chat_set_stream_interval(chat: *mut ApxChat, milliseconds: u32) {
    if let Some(chat) = unsafe { chat.as_mut() } {
        chat.stream_interval = std::time::Duration::from_millis(milliseconds.min(250) as u64);
    }
}

/// Forgets the conversation. The model stays loaded.
#[no_mangle]
pub extern "C" fn apx_chat_reset(chat: *mut ApxChat) {
    if let Some(chat) = unsafe { chat.as_mut() } {
        chat.reset();
    }
}

/// What the last turn cost. `out` must not be null; it is zeroed when there is no chat.
#[no_mangle]
pub extern "C" fn apx_chat_stats(chat: *const ApxChat, out: *mut ApxChatStats) {
    if out.is_null() {
        return;
    }
    unsafe { *out = chat.as_ref().map_or(ApxChatStats::default(), |c| c.stats()) };
}

/// Copies up to `capacity` of the last turn's generated token ids into `out` and
/// returns how many were copied. `out` may be null with a capacity of 0 to ask
/// for the count. A chat that has not run a turn returns 0.
#[no_mangle]
pub extern "C" fn apx_chat_last_token_ids(chat: *const ApxChat, out: *mut u32, capacity: i32) -> c_int {
    copy_ids(unsafe { chat.as_ref() }.map_or(&[], |chat| chat.last_tokens()), out, capacity)
}

/// The same for the ids the last turn was given as its prompt.
#[no_mangle]
pub extern "C" fn apx_chat_last_prompt_ids(chat: *const ApxChat, out: *mut u32, capacity: i32) -> c_int {
    copy_ids(unsafe { chat.as_ref() }.map_or(&[], |chat| chat.last_prompt()), out, capacity)
}

fn copy_ids(ids: &[u32], out: *mut u32, capacity: i32) -> c_int {
    if capacity < 0 || (capacity > 0 && out.is_null()) {
        return -1;
    }
    if out.is_null() {
        // The capacity is 0 here, so the caller is asking how many ids there are
        // and not for a copy. Returning what a copy would have copied answered 0.
        return ids.len() as c_int;
    }
    let count = ids.len().min(capacity as usize);
    if count > 0 {
        unsafe { std::ptr::copy_nonoverlapping(ids.as_ptr(), out, count) };
    }
    count as c_int
}

#[no_mangle]
pub extern "C" fn apx_chat_turns(chat: *const ApxChat) -> c_int {
    unsafe { chat.as_ref() }.map_or(0, |c| c.turns() as c_int)
}

/// The last error, or null. Owned by the chat; valid until the next call.
#[no_mangle]
pub extern "C" fn apx_chat_error(chat: *const ApxChat) -> *const c_char {
    if chat.is_null() {
        return last_error_ptr();
    }
    match unsafe { chat.as_ref() }.and_then(|c| c.error.as_ref()) {
        Some(e) => e.as_ptr(),
        None => last_error_ptr(),
    }
}

#[no_mangle]
pub extern "C" fn apx_chat_free(chat: *mut ApxChat) {
    if !chat.is_null() {
        drop(unsafe { Box::from_raw(chat) });
    }
}

// `apx_chat_open` can fail before a handle exists, so its message needs storage
// outside the struct. It is read on the same thread that wrote it.
thread_local! {
    static LAST_ERROR: std::cell::RefCell<Option<CString>> = const { std::cell::RefCell::new(None) };
}

pub(crate) fn set_last_error(message: &str) {
    LAST_ERROR.with(|slot| *slot.borrow_mut() = CString::new(message).ok());
}

fn last_error_ptr() -> *const c_char {
    LAST_ERROR.with(|slot| match slot.borrow().as_ref() {
        Some(e) => e.as_ptr(),
        None => std::ptr::null(),
    })
}

#[cfg(test)]
mod tests {
    use super::copy_ids;

    #[test]
    fn a_null_buffer_with_no_room_asks_for_the_count() {
        assert_eq!(copy_ids(&[7, 8, 9], std::ptr::null_mut(), 0), 3);
        assert_eq!(copy_ids(&[], std::ptr::null_mut(), 0), 0);
    }

    #[test]
    fn a_copy_takes_what_fits_and_reports_it() {
        let mut tight = [0u32; 2];
        assert_eq!(copy_ids(&[7, 8, 9], tight.as_mut_ptr(), 2), 2);
        assert_eq!(tight, [7, 8]);
        let mut roomy = [0u32; 4];
        assert_eq!(copy_ids(&[7, 8, 9], roomy.as_mut_ptr(), 4), 3);
        assert_eq!(roomy, [7, 8, 9, 0]);
    }

    #[test]
    fn bad_arguments_are_refused() {
        let mut out = [0u32; 2];
        assert_eq!(copy_ids(&[7], out.as_mut_ptr(), -1), -1);
        assert_eq!(copy_ids(&[7], std::ptr::null_mut(), 5), -1);
    }
}
