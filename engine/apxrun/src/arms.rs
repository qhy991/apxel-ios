//! One decode arm's greedy continuation of a prompt, with a timestamp for
//! every token and the engine's own encode/eval split where it has one.
//!
//! `apxrun_report` runs the same three arms to a text report. This module
//! returns the numbers instead, so the app's capability panel can show them
//! and a protocol script can collect them without parsing prose.
//!
//! Two things differ from `apxrun_report`, both deliberate:
//!
//! * the `forward` arm stamps the first token right after the prefill, so its
//!   first-token time is prefill plus sampling and its step count matches the
//!   other arms. `apxrun_report` stamps after the first `forward`, which leaves
//!   the prefill out of its first step and runs one `forward` whose token is
//!   never used. Its numbers are left alone so the phone reports stay
//!   comparable with the runs that produced them.
//! * the arm and timing environment variables are restored on every exit path,
//!   so a bench does not change how the next chat turn decodes.

use std::ffi::{c_char, c_int, OsString};
use std::fs;
use std::time::Instant;

use apxinf_core::Tensor;
use apxinf_model::llm_trait::{LlmInput, LlmTrait};
use apxinf_model::{GenerationOptions, LoadedModel};

use crate::chat::ApxChat;
use crate::{argmax, set_last_error, text, Arm};

pub const APX_ARM_FORWARD: c_int = 0;
pub const APX_ARM_SYNC: c_int = 1;
pub const APX_ARM_DEVICE: c_int = 2;

#[repr(C)]
pub struct ApxBenchSpec {
    pub prompt_ids: *const c_char,
    pub arm: c_int,
    pub tokens: c_int,
    pub engine_timing: c_int,
}

#[repr(C)]
pub struct ApxBenchResult {
    pub tokens: c_int,
    pub first_token_ms: f64,
    pub kv_ms: f64,
    pub total_ms: f64,
    pub ids: *mut u32,
    pub stamp_ms: *mut f64,
    pub encode_ms: *mut f64,
    pub eval_ms: *mut f64,
}

struct Run {
    ids: Vec<u32>,
    stamp_ms: Vec<f64>,
    kv_ms: f64,
    total_ms: f64,
}

/// An environment variable set for the length of a bench and put back after.
pub(crate) struct Scoped {
    name: &'static str,
    previous: Option<OsString>,
}

impl Scoped {
    pub(crate) fn set(name: &'static str, value: impl AsRef<std::ffi::OsStr>) -> Self {
        let previous = std::env::var_os(name);
        std::env::set_var(name, value);
        Self { name, previous }
    }
}

impl Drop for Scoped {
    fn drop(&mut self) {
        match self.previous.take() {
            Some(value) => std::env::set_var(self.name, value),
            None => std::env::remove_var(self.name),
        }
    }
}

fn host_token(llm: &dyn LlmTrait, logits: &Tensor) -> Result<u32, String> {
    let host = llm.backend().to_cpu(logits).map_err(|e| e.to_string())?;
    Ok(argmax(&host.to_f32_vec().map_err(|e| e.to_string())?))
}

fn decode(model: &mut LoadedModel, prompt: &[u32], tokens: usize, arm: Arm) -> Result<Run, String> {
    let started = Instant::now();
    let kv = Instant::now();
    {
        let llm = model.text_mut().map_err(|e| e.to_string())?;
        llm.reset();
        llm.prewarm_decode(prompt.len(), tokens);
    }
    let kv_ms = kv.elapsed().as_secs_f64() * 1e3;
    let mut stamp_ms = Vec::with_capacity(tokens);
    let ids = if arm == Arm::Forward {
        let llm = model.text_mut().map_err(|e| e.to_string())?;
        let logits = llm.prefill(LlmInput::text(prompt)).map_err(|e| e.to_string())?;
        let mut token = host_token(llm, &logits)?;
        let mut ids = Vec::with_capacity(tokens);
        for step in 0..tokens {
            ids.push(token);
            stamp_ms.push(started.elapsed().as_secs_f64() * 1e3);
            if step + 1 == tokens {
                break;
            }
            let logits = llm
                .forward(&[token], (prompt.len() + step) as u32)
                .map_err(|e| e.to_string())?;
            token = host_token(llm, &logits)?;
        }
        ids
    } else {
        let mut options = GenerationOptions::greedy(tokens, None);
        options.max_new_tokens = Some(tokens);
        options.eos_token_ids = Some(Vec::new());
        let output = model
            .generate_streaming_with_options(LlmInput::text(prompt), &options, |_| {
                stamp_ms.push(started.elapsed().as_secs_f64() * 1e3);
            })
            .map_err(|e| e.to_string())?;
        output.token_ids()
    };
    if ids.len() != tokens || stamp_ms.len() != tokens {
        return Err(format!("arm produced {} ids and {} stamps for {tokens} tokens", ids.len(), stamp_ms.len()));
    }
    Ok(Run {
        ids,
        stamp_ms,
        kv_ms,
        total_ms: started.elapsed().as_secs_f64() * 1e3,
    })
}

/// The engine's `timing rows=N encode X ms, eval Y ms` lines, in order.
fn parse_timing(printed: &str) -> Vec<(f64, f64)> {
    printed
        .lines()
        .filter_map(|line| {
            let words: Vec<&str> = line.split_whitespace().collect();
            if words.first() != Some(&"timing") {
                return None;
            }
            Some((words.get(3)?.parse().ok()?, words.get(6)?.parse().ok()?))
        })
        .collect()
}

fn scratch_path(tag: &str) -> std::path::PathBuf {
    std::env::temp_dir().join(format!(
        "apxrun-{tag}-{}-{}.txt",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0)
    ))
}

fn run(chat: &mut ApxChat, spec: &ApxBenchSpec, out: &mut ApxBenchResult) -> Result<(), String> {
    let arm = Arm::from_code(spec.arm)?;
    let prompt: Vec<u32> = text(spec.prompt_ids)?
        .split(',')
        .filter(|part| !part.trim().is_empty())
        .map(|part| part.trim().parse::<u32>().map_err(|e| e.to_string()))
        .collect::<Result<_, _>>()?;
    if prompt.is_empty() {
        return Err("empty prompt".into());
    }
    let tokens = spec.tokens.max(0) as usize;
    let timing_path = scratch_path("timing");
    let _arm = Scoped::set("APXINF_MLX_SYNC_DECODE", if arm == Arm::Device { "0" } else { "1" });
    let _timing = (spec.engine_timing != 0).then(|| Scoped::set("APXINF_MINICPM5_TIMING", &timing_path));
    let timing = if spec.engine_timing != 0 {
        let _ = fs::File::create(&timing_path);
        let run = decode(chat.model_mut(), &prompt, tokens, arm);
        let printed = fs::read_to_string(&timing_path).unwrap_or_default();
        let _ = fs::remove_file(&timing_path);
        (run?, parse_timing(&printed))
    } else {
        (decode(chat.model_mut(), &prompt, tokens, arm)?, Vec::new())
    };
    let (run, timing) = timing;
    out.tokens = tokens as c_int;
    out.first_token_ms = run.stamp_ms[0];
    out.kv_ms = run.kv_ms;
    out.total_ms = run.total_ms;
    // SAFETY: the caller sized each buffer for `spec.tokens`, and the run
    // produced exactly that many ids and stamps.
    unsafe {
        std::ptr::copy_nonoverlapping(run.ids.as_ptr(), out.ids, tokens);
        std::ptr::copy_nonoverlapping(run.stamp_ms.as_ptr(), out.stamp_ms, tokens);
        for index in 0..tokens {
            let (encode, eval) = timing.get(index).copied().unwrap_or((-1.0, -1.0));
            *out.encode_ms.add(index) = encode;
            *out.eval_ms.add(index) = eval;
        }
    }
    Ok(())
}

/// Runs one arm on an open chat. Returns 0 on success, 1 on a failure the chat
/// names, 2 on bad arguments. `out` is zeroed with `first_token_ms = -1` first,
/// so a failed call never leaves stale numbers behind.
#[no_mangle]
pub extern "C" fn apx_chat_bench_arms(
    chat: *mut ApxChat,
    spec: *const ApxBenchSpec,
    out: *mut ApxBenchResult,
) -> c_int {
    let Some(chat) = (unsafe { chat.as_mut() }) else {
        set_last_error("null chat");
        return 2;
    };
    let Some(spec) = (unsafe { spec.as_ref() }) else {
        chat.set_error("null spec");
        return 2;
    };
    let Some(out) = (unsafe { out.as_mut() }) else {
        chat.set_error("null result");
        return 2;
    };
    out.tokens = 0;
    out.first_token_ms = -1.0;
    out.kv_ms = -1.0;
    out.total_ms = -1.0;
    let usable = spec.tokens >= 2
        && !spec.prompt_ids.is_null()
        && !out.ids.is_null()
        && !out.stamp_ms.is_null()
        && !out.encode_ms.is_null()
        && !out.eval_ms.is_null();
    if !usable {
        chat.set_error("spec.tokens must be at least 2 and every result buffer must be set");
        return 2;
    }
    if !chat.owns_current_thread() {
        chat.set_error("bench must run on the thread that opened the chat");
        return 2;
    }
    let done = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(chat, spec, out)));
    match done {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => {
            chat.set_error(&e);
            1
        }
        Err(_) => {
            chat.set_error("panicked during the bench");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::parse_timing;

    #[test]
    fn reads_engine_timing_lines() {
        let printed = "timing rows=21 encode 12.345 ms, eval 678.901 ms\nnoise\ntiming rows=1 encode 1.000 ms, eval 2.000 ms\n";
        assert_eq!(parse_timing(printed), vec![(12.345, 678.901), (1.0, 2.0)]);
    }

    #[test]
    fn timing_without_numbers_is_skipped() {
        assert_eq!(parse_timing("timing rows=1 encode ms, eval ms\n"), Vec::new());
    }
}
