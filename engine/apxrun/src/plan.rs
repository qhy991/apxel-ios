//! A single function-calling request. No shared history, tools or partial calls
//! are ever published into a subsequent chat turn.
use super::{cstr, emit, guarded, ApxChat, ApxChatStats, ApxStop, PieceFn};
use apxinf_model::llm_trait::LlmInput;
use apxinf_tokenizer::ChatMessage;
use std::ffi::{c_char, c_int, c_void};

impl ApxChat {
    fn plan(
        &mut self,
        user: String,
        tools: &str,
        limit: i32,
        stop: Option<&ApxStop>,
        cb: PieceFn,
        ctx: *mut c_void,
    ) -> Result<(), String> {
        if !self.owns_current_thread() || !(1..=1024).contains(&limit) || tools.len() > 16384 {
            return Err("invalid planning request".into());
        }
        let tools: serde_json::Value = serde_json::from_str(tools).map_err(|e| e.to_string())?;
        let list = tools
            .as_array()
            .filter(|l| (1..=16).contains(&l.len()))
            .ok_or("invalid tool schema")?;
        if !list
            .iter()
            .all(|t| t["type"] == "function" && t["function"]["name"].is_string())
        {
            return Err("invalid tool definition".into());
        }
        let mut options = serde_json::Map::new();
        options.insert("tools".into(), tools);
        options.insert("enable_thinking".into(), self.thinking.into());
        let messages = [
            ChatMessage::system("只调用一个最合适的工具。禁止解释。"),
            ChatMessage::user(user),
        ];
        let prompt = self
            .tokenizer
            .apply_chat_template_with_options(&messages, &options)
            .map_err(|e| e.to_string())?;
        let ids = self.tokenizer.encode(&prompt).map_err(|e| e.to_string())?;
        let opts = self.generation_options(limit);
        let start = std::time::Instant::now();
        let mut first = None;
        let record = |_: apxinf_model::GeneratedToken| {
            first.get_or_insert_with(|| start.elapsed().as_secs_f64());
        };
        let input = LlmInput::text(&ids);
        let generated = match stop {
            Some(stop) => self
                .model
                .generate_streaming_cancellable(input, &opts, &stop.0, record),
            None => self
                .model
                .generate_streaming_with_options(input, &opts, record),
        }
        .map_err(|e| e.to_string())?
        .token_ids();
        self.stats = ApxChatStats {
            tokens: generated.len() as i32,
            seconds: start.elapsed().as_secs_f64(),
            first_token_seconds: first.unwrap_or(-1.),
        };
        let complete = generated.last().is_some_and(|id| self.eos.contains(id))
            && !stop.is_some_and(|s| s.0.is_cancelled());
        let text = if complete {
            self.tokenizer
                .decode_with_options(&generated[..generated.len() - 1], false)
                .map_err(|e| e.to_string())?
        } else {
            String::new()
        };
        let answer = if self.thinking {
            text.split_once("</think>").map_or("", |(_, v)| v)
        } else {
            &text
        };
        emit(cb, ctx, answer.trim(), true);
        Ok(())
    }
}

#[no_mangle]
pub extern "C" fn apx_chat_plan(
    chat: *mut ApxChat,
    stop: *mut ApxStop,
    user: *const c_char,
    tools: *const c_char,
    limit: i32,
    cb: PieceFn,
    ctx: *mut c_void,
) -> c_int {
    let Some(chat) = (unsafe { chat.as_mut() }) else {
        return 2;
    };
    guarded(chat, |chat| {
        chat.plan(
            cstr(user)?,
            &cstr(tools)?,
            limit,
            unsafe { stop.as_ref() },
            cb,
            ctx,
        )
    })
}
