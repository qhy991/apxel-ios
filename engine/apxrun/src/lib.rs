//! C entry point for the Apx15B iOS app: run MiniCPM5-15B-A2.5B through
//! apxinf on the LES GGUF the llama.cpp engine reads, and write a report in
//! the same shape as the app's llama.cpp runner.
mod arms;
mod asr;
mod auxiliary;
mod bench;
mod build_info;
mod capture;
mod chat;
mod decision;
mod metal_qwen35;
mod omni;
mod tts;

use std::ffi::{c_char, c_int, CStr};
use std::fs::OpenOptions;
use std::io::Write;
use std::time::Instant;

use apxinf_core::Device;
use apxinf_model::llm_trait::LlmInput;
use apxinf_model::{AutoModel, GenerationOptions, LoadOptions, LoadedModel};

#[repr(C)]
pub struct ApxRunOptions {
    pub model_path: *const c_char,
    pub tokenizer_path: *const c_char,
    pub report_path: *const c_char,
    /// Comma-separated prompt token ids (already chat-formatted).
    pub prompt_ids: *const c_char,
    pub max_tokens: i32,
    pub runs: i32,
    /// Resident footprint in GiB, measured by the app.
    pub resident_gib: Option<extern "C" fn() -> f64>,
}

pub(crate) fn text(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

/// Trim unused MLX allocations as the app changes model families.
#[no_mangle]
pub extern "C" fn apx_trim_model_cache() {
    auxiliary::apx_set_aux_reuse(0);
    let _ = apxinf_mlx::clear_cache();
}

/// Where the loader's mapping line went while the model opened, or null when
/// the open failed before anything was printed.
#[no_mangle]
pub extern "C" fn apx_last_open_mapping_line() -> *const c_char {
    capture::last_mapping_line().unwrap_or(std::ptr::null())
}

pub(crate) fn set_last_error(message: &str) {
    chat::set_last_error(message)
}

fn argmax(v: &[f32]) -> u32 {
    v.iter()
        .enumerate()
        .fold((0usize, f32::NEG_INFINITY), |b, (i, &x)| if x > b.1 { (i, x) } else { b })
        .0 as u32
}

fn run(o: &ApxRunOptions, out: &mut std::fs::File) -> Result<(), String> {
    let resident = || o.resident_gib.map(|f| f()).unwrap_or(-1.0);
    let model_path = text(o.model_path)?;
    let tokenizer = apxinf_tokenizer::Tokenizer::from_file(text(o.tokenizer_path)?).map_err(|e| e.to_string())?;
    let prompt: Vec<u32> = text(o.prompt_ids)?
        .split(',')
        .filter(|s| !s.trim().is_empty())
        .map(|s| s.trim().parse::<u32>().map_err(|e| e.to_string()))
        .collect::<Result<_, _>>()?;
    let w = |out: &mut std::fs::File, s: String| {
        let _ = out.write_all(s.as_bytes());
        let _ = out.flush();
    };
    // APX15B_ROUNDS and APX15B_ROUND_TOKENS size the benchmark below; the two
    // fields named here are what the app's launcher passes and are kept so the
    // report says what was asked for.
    w(out, format!("=== Apx15B apxinf run ===\nmodel          {model_path}\nprompt ids     {} tokens\nrequested      max_tokens {}  runs {}  greedy\nresident       {:.2} GiB at start\n", prompt.len(), o.max_tokens, o.runs, resident()));

    // APX15B_TRACE=1 routes the model's per-layer trace into this report.
    if std::env::var_os("APX15B_TRACE").is_some() {
        std::env::set_var("APXINF_MINICPM5_TRACE", text(o.report_path)?);
    }
    // APX15B_TIMING=1 appends the per-step encode/eval split to the report without
    // synchronizing inside the step.
    if std::env::var_os("APX15B_TIMING").is_some() {
        std::env::set_var("APXINF_MINICPM5_TIMING", text(o.report_path)?);
    }
    // The kernel fusions are the default. APX15B_ORDERED=1 runs the ordered
    // op chains instead, which is the build that measured 33.8 tok/s; the two
    // runs on the phone are the A/B.
    if std::env::var_os("APX15B_ORDERED").is_some() {
        std::env::set_var("APXINF_MINICPM5_ORDERED", "1");
    }
    // APX15B_BENCH=1 runs the device micro-benchmarks on the GGUF and stops.
    if std::env::var_os("APX15B_BENCH").is_some() {
        w(out, "=== Apx15B apxinf device micro-benchmarks ===\n".into());
        let result = bench::run(std::path::Path::new(&model_path), out);
        if let Err(e) = &result {
            w(out, format!("BENCH FAILED: {e}\n"));
        }
        return result;
    }
    let options = LoadOptions { model_name: Some("metal_minicpm5_moe".into()), ..LoadOptions::default() };
    let t = Instant::now();
    let mut model = AutoModel::load_model(Device::Metal(0), &model_path, &options).map_err(|e| e.to_string())?;
    w(out, format!("load           {:.2} s, resident {:.2} GiB\n", t.elapsed().as_secs_f64(), resident()));

    // One launch, several decode paths, rotated so that drift within the launch
    // favours none of them. One path's tok/s cannot resolve a few percent on a
    // phone whose launch-to-launch spread is wider than that.
    //
    //   forward  the loop this app used until now: `forward`, then a 261 KB
    //            readback and an argmax on the host. Every earlier report is
    //            this arm.
    //   sync     the shared generation driver with synchronous decode: the same
    //            graph, but the readback is one U32.
    //   device   the shared driver with overlapping decode: the next step is
    //            built while the current one runs.
    //
    // APX15B_DECODE_ARMS=forward,device picks the arms; APX15B_ROUNDS and
    // APX15B_ROUND_TOKENS set the size of the launch.
    let arms: Vec<Arm> = match std::env::var("APX15B_DECODE_ARMS") {
        Ok(list) => list
            .split(',')
            .filter(|s| !s.trim().is_empty())
            .map(|s| Arm::parse(s.trim()))
            .collect::<Result<_, _>>()?,
        Err(_) => Arm::ALL.to_vec(),
    };
    if arms.is_empty() {
        return Err("APX15B_DECODE_ARMS names no arm".into());
    }
    let rounds = std::env::var("APX15B_ROUNDS").ok().and_then(|v| v.parse::<usize>().ok()).unwrap_or(6).max(1);
    let round_tokens = std::env::var("APX15B_ROUND_TOKENS").ok().and_then(|v| v.parse::<usize>().ok()).unwrap_or(24).max(2);
    w(out, format!(
        "decode arms    {} x {rounds} rounds x {round_tokens} tokens\n",
        arms.iter().map(|a| a.name()).collect::<Vec<_>>().join(",")
    ));

    let mut pooled: Vec<Vec<f64>> = vec![Vec::new(); arms.len()];
    // Indexed by arm, then by round: the paired differences below compare the
    // same arm with the first arm inside one round.
    let mut round_medians: Vec<Vec<f64>> = vec![Vec::new(); arms.len()];
    let mut first_ids: Vec<Vec<u32>> = vec![Vec::new(); arms.len()];
    let mut ids_agree = true;
    for round in 0..rounds {
        for slot in 0..arms.len() {
            // Rotating the order keeps every arm in every position once per
            // `arms.len()` rounds, so a warming phone hits them equally.
            let index = (slot + round) % arms.len();
            let arm = arms[index];
            // A launch that stalls leaves the report at the last line written, so
            // the pair of lines around each arm names the one it died in.
            w(out, format!("round {round} arm {:<8} start\n", arm.name()));
            let label = format!("round {round} arm {:<8}", arm.name());
            let (ids, stamps) = generate(&mut model, &prompt, round_tokens, arm, out, &label)?;
            let mut steps = steps(&stamps);
            let round_median = median(&mut steps);
            round_medians[index].push(round_median);
            pooled[index].extend(steps);
            w(out, format!("round {round} arm {:<8} done, median {round_median:.2} ms\n", arm.name()));
            if round == 0 {
                let text = tokenizer.decode(&ids).unwrap_or_else(|e| format!("<decode failed: {e}>"));
                w(out, format!("\n=== arm {}, round 0 ===\n{text}\ntoken ids      {:?}\n", arm.name(), &ids[..ids.len().min(48)]));
                first_ids[index] = ids;
            } else if first_ids[index] != ids {
                ids_agree = false;
            }
        }
    }

    w(out, "\n=== summary ===\n".into());
    // `median` sorts each round's steps in place; the pooled set is six sorted
    // runs concatenated, which is not sorted, so it is sorted once here.
    for steps in &mut pooled {
        steps.sort_by(f64::total_cmp);
    }
    let mut medians = Vec::with_capacity(arms.len());
    for (index, arm) in arms.iter().enumerate() {
        let sorted = &pooled[index];
        let mean = sorted.iter().sum::<f64>() / sorted.len() as f64;
        let median = sorted[sorted.len() / 2];
        medians.push(median);
        w(out, format!(
            "arm {:<8} {} steps, median {:.2} ms, mean {:.2} ms = {:.2} tok/s; min {:.2}, p90 {:.2}, max {:.2}; resident {:.2} GiB\n",
            arm.name(),
            sorted.len(),
            median,
            mean,
            1000.0 / mean,
            sorted[0],
            sorted[sorted.len() * 9 / 10],
            sorted[sorted.len() - 1],
            resident()
        ));
    }
    // Paired by round, since the rounds share one phone state: the difference
    // per round is the measurement, and the count of rounds is the evidence.
    for (index, arm) in arms.iter().enumerate().skip(1) {
        let mut diffs: Vec<f64> = (0..rounds).map(|r| round_medians[index][r] - round_medians[0][r]).collect();
        let faster = diffs.iter().filter(|&&d| d < 0.0).count();
        let median_diff = median(&mut diffs);
        w(out, format!(
            "{:<8} vs {:<8} median of round differences {:+.2} ms ({:+.1}% of the {} median {:.2} ms), faster in {faster} of {rounds} rounds\n",
            arm.name(),
            arms[0].name(),
            median_diff,
            100.0 * median_diff / medians[0],
            arms[0].name(),
            medians[0],
        ));
    }
    w(out, format!(
        "token ids      {}\n",
        if ids_agree { "identical across arms and rounds" } else { "DIFFER between arms or rounds" }
    ));
    Ok(())
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Arm {
    Forward,
    Sync,
    Device,
}

impl Arm {
    const ALL: [Arm; 3] = [Arm::Forward, Arm::Sync, Arm::Device];

    fn name(self) -> &'static str {
        match self {
            Arm::Forward => "forward",
            Arm::Sync => "sync",
            Arm::Device => "device",
        }
    }

    fn parse(name: &str) -> Result<Arm, String> {
        match name {
            "forward" => Ok(Arm::Forward),
            "sync" => Ok(Arm::Sync),
            "device" => Ok(Arm::Device),
            other => Err(format!("unknown decode arm {other}; use forward, sync or device")),
        }
    }

    /// The code the C header names in `APX_ARM_*`.
    pub(crate) fn from_code(code: c_int) -> Result<Arm, String> {
        match code {
            arms::APX_ARM_FORWARD => Ok(Arm::Forward),
            arms::APX_ARM_SYNC => Ok(Arm::Sync),
            arms::APX_ARM_DEVICE => Ok(Arm::Device),
            other => Err(format!("unknown decode arm code {other}; use APX_ARM_FORWARD, APX_ARM_SYNC or APX_ARM_DEVICE")),
        }
    }
}

fn median(values: &mut [f64]) -> f64 {
    values.sort_by(f64::total_cmp);
    values[values.len() / 2]
}

/// One run's decode steps in milliseconds, with the last token's window left
/// out.
///
/// That window is not a step in the overlapping arm: the final step is already
/// on the GPU when the second-to-last token is published, so the window times
/// what is left of it, and it measured 0.74 ms where the same step's
/// neighbours measured 6 ms. Dropping it in every arm costs the synchronous
/// arms one ordinary step and removes the bias.
fn steps(stamps: &[Instant]) -> Vec<f64> {
    stamps[..stamps.len().saturating_sub(1)]
        .windows(2)
        .map(|pair| (pair[1] - pair[0]).as_secs_f64() * 1e3)
        .collect()
}

/// One arm's greedy continuation of `prompt`. Returns the ids and the instant
/// each became known, so that `stamps[i] - stamps[i - 1]` is one decode step
/// in every arm: the step that turns token `i - 1` into token `i`.
///
/// `out` receives one line per token for the first four tokens. A launch that
/// stalls then says where: no token line means the prefill never returned, and
/// a token line means the stall is in a later step.
fn generate(model: &mut LoadedModel, prompt: &[u32], tokens: usize, arm: Arm, out: &mut std::fs::File, label: &str) -> Result<(Vec<u32>, Vec<Instant>), String> {
    // The driver reads this on every request, so the arms can alternate inside
    // one process.
    std::env::set_var("APXINF_MLX_SYNC_DECODE", if arm == Arm::Device { "0" } else { "1" });
    model.reset().map_err(|e| e.to_string())?;
    if arm == Arm::Forward {
        let llm = model.text_mut().map_err(|e| e.to_string())?;
        let logits = llm.prefill(LlmInput::text(prompt)).map_err(|e| e.to_string())?;
        let mut token = argmax(&llm.backend().to_cpu(&logits).map_err(|e| e.to_string())?.to_f32_vec().map_err(|e| e.to_string())?);
        let mut ids = Vec::with_capacity(tokens);
        let mut stamps = Vec::with_capacity(tokens);
        for step in 0..tokens {
            ids.push(token);
            let logits = llm.forward(&[token], (prompt.len() + step) as u32).map_err(|e| e.to_string())?;
            token = argmax(&llm.backend().to_cpu(&logits).map_err(|e| e.to_string())?.to_f32_vec().map_err(|e| e.to_string())?);
            stamps.push(Instant::now());
            if step < 4 {
                let _ = writeln!(out, "{label} token {} in {:.1} ms", step + 1, stamps[step].duration_since(stamps[0]).as_secs_f64() * 1e3);
                let _ = out.flush();
            }
        }
        return Ok((ids, stamps));
    }
    let mut options = GenerationOptions::greedy(tokens, None);
    options.max_new_tokens = Some(tokens);
    options.eos_token_ids = Some(Vec::new());
    let mut stamps = Vec::with_capacity(tokens);
    let started = Instant::now();
    let output = model
        .generate_streaming_with_options(LlmInput::text(prompt), &options, |_| {
            stamps.push(Instant::now());
            if stamps.len() <= 4 {
                let _ = writeln!(out, "{label} token {} in {:.1} ms", stamps.len(), stamps[stamps.len() - 1].duration_since(started).as_secs_f64() * 1e3);
                let _ = out.flush();
            }
        })
        .map_err(|e| e.to_string())?;
    Ok((output.token_ids(), stamps))
}

/// Returns 0 on success. Errors are written to the report.
#[no_mangle]
pub extern "C" fn apxrun_report(options: *const ApxRunOptions) -> i32 {
    let o = unsafe { &*options };
    let Ok(path) = text(o.report_path) else { return 2 };
    let Ok(mut out) = OpenOptions::new().create(true).append(true).open(&path) else { return 2 };
    // The default hook prints to stderr, which the report never sees.
    let hook_path = path.clone();
    std::panic::set_hook(Box::new(move |info| {
        if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&hook_path) {
            let _ = writeln!(f, "panic: {info}");
        }
    }));
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(o, &mut out)));
    match result {
        Ok(Ok(())) => {
            let _ = writeln!(out, "done");
            0
        }
        Ok(Err(e)) => {
            let _ = writeln!(out, "APXINF FAILED: {e}\ndone");
            1
        }
        Err(_) => {
            let _ = writeln!(out, "APXINF PANICKED\ndone");
            1
        }
    }
}
