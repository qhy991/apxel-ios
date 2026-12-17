//! A single function-calling request. No shared history, tools or partial calls
//! are ever published into a subsequent chat turn.
use super::{cstr, emit, guarded, ApxChat, ApxChatStats, ApxStop, PieceFn};
use apxinf_model::llm_trait::LlmInput;
use apxinf_tokenizer::ChatMessage;
use std::ffi::{c_char, c_int, c_void};

// Only the initial system turn (including tool definitions) can be cached.
// Never use a longest common prefix of two user messages.
fn system_end(ids: &[u32], start: Option<u32>, end: Option<u32>) -> usize {
    let (Some(start), Some(end)) = (start, end) else {
        return 0;
    };
    if ids.first() != Some(&start) {
        return 0;
    }
    match ids[1..].iter().position(|&id| id == start || id == end) {
        Some(i) if ids[i + 1] == end && i + 2 < ids.len() => i + 2,
        _ => 0,
    }
}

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
        let mut prompt = self
            .tokenizer
            .apply_chat_template_with_options(&messages, &options)
            .map_err(|e| e.to_string())?;
        // Direct routing starts inside one function call. The model still
        // chooses its name and arguments. Swift validates the full envelope.
        let opening = if !self.thinking && prompt.ends_with("</think>\n\n") {
            "<tool_call>\n<function="
        } else {
            ""
        };
        prompt.push_str(opening);
        let ids = self.tokenizer.encode(&prompt).map_err(|e| e.to_string())?;
        let opts = self.generation_options(limit);
        let start = std::time::Instant::now();
        let mut first = None;
        let record = |_: apxinf_model::GeneratedToken| {
            first.get_or_insert_with(|| start.elapsed().as_secs_f64());
        };
        let input = LlmInput::text(&ids);
        let boundary = if prompt.starts_with("<|im_start|>system\n") {
            system_end(
                &ids,
                self.tokenizer.token_to_id("<|im_start|>"),
                self.tokenizer.token_to_id("<|im_end|>"),
            )
        } else {
            0
        };
        let result = crate::metal_qwen35::with_plan_prefix(boundary, || match stop {
            Some(stop) => self
                .model
                .generate_streaming_cancellable(input, &opts, &stop.0, record),
            None => self
                .model
                .generate_streaming_with_options(input, &opts, record),
        });
        // Drop the active request on success, cancellation and generation errors.
        // The model owns a separate snapshot of only the fixed system turn.
        if let apxinf_model::LoadedModel::Text { model, .. } = &mut self.model {
            model.reset();
        }
        let generated = result.map_err(|e| e.to_string())?.token_ids();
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
        if complete && !opening.is_empty() {
            emit(cb, ctx, &format!("{opening}{}", answer.trim_end()), true);
        } else {
            emit(cb, ctx, answer.trim(), true);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_cache_a_complete_leading_system_turn() {
        let boundary = |ids: &[u32]| system_end(ids, Some(10), Some(11));
        assert_eq!(boundary(&[10, 8, 11, 10, 9, 11]), 3);
        assert_eq!(boundary(&[10, 8, 11, 10, 7, 11]), 3);
        assert_eq!(boundary(&[10, 8, 10, 7, 11, 10]), 0);
        assert_eq!(boundary(&[10, 8, 11]), 0);
        assert_eq!(boundary(&[10, 8]), 0);
        assert_eq!(boundary(&[]), 0);
        assert_eq!(system_end(&[10, 8, 11, 10], None, Some(11)), 0);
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
