//! One decision request on a loaded decision family, for the Apx15B iOS app.
//!
//! Two protocols reach this, told apart by the request's own shape. A d3 request
//! carries one `question`, because d3 scores an encoded prompt's package codes
//! and the package's `d3_format.py` is what defines that prompt; `d3_prompt`
//! renders it. A Clef request carries `questions` and is the `DecisionSchema`
//! the family encodes itself.

use std::ffi::{c_char, CStr};
use std::fs::OpenOptions;
use std::io::Write;
use std::os::raw::c_int;
use std::time::Instant;

use crate::auxiliary::Auxiliary;
use apxinf_model::decision::{DecisionInput, DecisionSchema};
use apxinf_tokenizer::Tokenizer;
use serde_json::Value;

// The prompt builder is a sibling file rather than a submodule, so this module resolves
// the same way whether it is declared inside the shim crate or included by path from
// the Mac harness, which has no `super::d3_prompt`.
#[path = "d3_prompt.rs"]
mod d3_prompt;

use d3_prompt::{candidate_count, d3_prompt};

/// What the process may still dirty before it hits its memory limit, as the
/// report's `, available …` tail. The phone reports the real figure; macOS
/// returns 0, and the tail is then empty.
fn headroom() -> String {
    extern "C" {
        fn os_proc_available_memory() -> usize;
    }
    match unsafe { os_proc_available_memory() } {
        0 => String::new(),
        bytes => format!(", available {:.2} GiB", bytes as f64 / (1u64 << 30) as f64),
    }
}

/// Runs one request and writes the report. `resident` is the app's footprint
/// probe; the Mac harness passes its own.
pub fn run(
    model_path: &str,
    request_json: &str,
    out: &mut dyn Write,
    resident: &dyn Fn() -> f64,
) -> Result<(), String> {
    run_scored(model_path, request_json, out, resident, &mut Vec::new())
}

fn run_scored(
    model_path: &str,
    request_json: &str,
    out: &mut dyn Write,
    resident: &dyn Fn() -> f64,
    scores: &mut Vec<f32>,
) -> Result<(), String> {
    let request: Value =
        serde_json::from_str(request_json).map_err(|e| invalid(format!("decision request: {e}")))?;
    let one_line = serde_json::to_string(&request).map_err(|e| e.to_string())?;
    writeln!(out, "=== Apx15B apxinf decision ===\nmodel          {model_path}\nrequest        {one_line}\nresident       {:.2} GiB at start{}", resident(), headroom()).map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;

    let started = Instant::now();
    let mut loaded = Auxiliary::load(model_path)?;
    let model = &mut loaded.model;
    writeln!(out, "load           {:.3} s, resident {:.2} GiB{}", started.elapsed().as_secs_f64(), resident(), headroom())
        .map_err(|e| e.to_string())?;

    let decided = Instant::now();
    // The forward is lazy, so its memory lands inside this call and nothing
    // after it. A report that ends here was killed inside the forward.
    writeln!(out, "forward        starting, resident {:.2} GiB{}", resident(), headroom())
        .map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;
    if request.get("questions").is_some() {
        let schema = DecisionSchema::from_json(request_json).map_err(|e| e.to_string())?;
        let output = model.decide_schema(&schema).map_err(|e| e.to_string())?;
        writeln!(out, "family         clef\nquestions      {}", output.answers.len()).map_err(|e| e.to_string())?;
        for answer in &output.answers {
            let selected = answer.selected().map_err(|e| e.to_string())?;
            writeln!(out, "question {} selected {} p={:.4}", answer.question_id, selected.code, selected.probability)
                .map_err(|e| e.to_string())?;
            for score in &answer.scores {
                scores.push(score.probability);
                writeln!(out, "  option {:<24} {:.4}", score.code, score.probability).map_err(|e| e.to_string())?;
            }
        }
    } else {
        let question = request
            .get("question")
            .ok_or_else(|| invalid("a d3 request needs a `question`; a Clef request needs `questions`"))?;
        let codes = model.decision_code_names().map_err(|e| e.to_string())?.to_vec();
        let tokenizer = match &loaded.tokenizer {
            Some(tokenizer) => tokenizer,
            None => loaded.tokenizer.insert(
                Tokenizer::from_file(std::path::Path::new(model_path).join("tokenizer.json"))
                    .map_err(|e| e.to_string())?,
            ),
        };
        let state = request.get("state").unwrap_or(&Value::Null);
        let prompt = d3_prompt(tokenizer, state, question, &codes)?;
        let ids = tokenizer.encode(&prompt).map_err(|e| e.to_string())?;
        let count = candidate_count(question)?;
        let output = model
            .decide(DecisionInput::text(&ids, count))
            .map_err(|e| e.to_string())?;
        let selected = output.selected().map_err(|e| e.to_string())?;
        writeln!(
            out,
            "family         d3\nprompt tokens  {}\ncandidates     {count}\nprompt         {prompt:?}",
            ids.len()
        )
        .map_err(|e| e.to_string())?;
        writeln!(out, "selected       {} p={:.4}", selected.code, selected.probability)
            .map_err(|e| e.to_string())?;
        for score in &output.scores {
            scores.push(score.probability);
            writeln!(out, "  code {:<4} token {:<6} {:.4}", score.code, score.token_id, score.probability)
                .map_err(|e| e.to_string())?;
        }
    }
    writeln!(
        out,
        "decide         {:.3} s\nresident       {:.2} GiB{}",
        decided.elapsed().as_secs_f64(),
        resident(),
        headroom()
    )
    .map_err(|e| e.to_string())?;
    loaded.recycle();
    Ok(())
}

fn invalid(message: impl Into<String>) -> String {
    message.into()
}

fn cstr(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

/// Runs one decision request and writes the report. Returns 0 on success; a
/// failure is written to the report as `APXINF FAILED: ...` followed by `done`.
#[no_mangle]
pub extern "C" fn apx_decide_run(
    model_path: *const c_char,
    request_json: *const c_char,
    report_path: *const c_char,
    resident_gib: Option<extern "C" fn() -> f64>,
) -> c_int {
    let (Ok(model_path), Ok(request), Ok(path)) = (cstr(model_path), cstr(request_json), cstr(report_path)) else {
        return 2;
    };
    let Ok(mut out) = OpenOptions::new().create(true).append(true).open(&path) else {
        return 2;
    };
    let resident = || resident_gib.map(|f| f()).unwrap_or(-1.0);
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run(&model_path, &request, &mut out, &resident)
    }));
    let status = match result {
        Ok(Ok(())) => 0,
        Ok(Err(e)) => {
            let _ = writeln!(out, "APXINF FAILED: {e}");
            1
        }
        Err(_) => {
            let _ = writeln!(out, "APXINF PANICKED");
            1
        }
    };
    let _ = writeln!(out, "done");
    status
}

/// Single choice question, in option ID order. Keep user text out of report files.
#[no_mangle]
pub extern "C" fn apx_decide_scores(
    model_path: *const c_char,
    request_json: *const c_char,
    output: *mut f32,
    count: c_int,
) -> c_int {
    if output.is_null() || !(2..=8).contains(&count) {
        return 2;
    }
    let (Ok(path), Ok(request)) = (cstr(model_path), cstr(request_json)) else {
        return 2;
    };
    let result = std::panic::catch_unwind(|| {
        let mut scores = Vec::new();
        run_scored(&path, &request, &mut std::io::sink(), &|| -1.0, &mut scores)?;
        Ok::<_, String>(scores)
    });
    match result {
        Ok(Ok(scores)) if scores.len() == count as usize && scores.iter().all(|v| v.is_finite()) => {
            // The C caller supplies a writable buffer of count floats.
            unsafe { std::ptr::copy_nonoverlapping(scores.as_ptr(), output, scores.len()) };
            0
        }
        _ => 1,
    }
}
