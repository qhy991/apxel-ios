//! One speech request on a loaded TTS family, for the Apx15B iOS app.
//!
//! The family is non-streaming, so one call produces the whole waveform. The
//! app gets a 16-bit PCM WAV file it can play, and the report says what the
//! request was, what the family's contract reports, and what the waveform
//! measures — a clip that decodes to silence or to values outside `[-1, 1]`
//! is reported rather than written as if it were speech.

use std::ffi::{c_char, CStr};
use std::fs::OpenOptions;
use std::io::Write;
use std::os::raw::c_int;
use std::time::Instant;

use apxinf_core::Device;
use apxinf_model::tts_trait::{TtsExtension, TtsRequest, TtsSampling};
use apxinf_model::{AutoModel, LoadOptions};

/// 16-bit PCM mono WAV: 44-byte header, then one little-endian sample per frame.
fn wav(samples: &[f32], sample_rate: u32) -> Vec<u8> {
    let frames = samples.len() as u32;
    let data = frames * 2;
    let mut out = Vec::with_capacity(44 + data as usize);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36 + data).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // mono
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&(sample_rate * 2).to_le_bytes());
    out.extend_from_slice(&2u16.to_le_bytes());
    out.extend_from_slice(&16u16.to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data.to_le_bytes());
    for &sample in samples {
        let clamped = sample.clamp(-1.0, 1.0);
        out.extend_from_slice(&((clamped * 32767.0) as i16).to_le_bytes());
    }
    out
}

/// Root-mean-square level and peak of a waveform, in the units the samples
/// are in. An empty waveform reports zeros rather than a NaN.
fn level(samples: &[f32]) -> (f64, f32) {
    if samples.is_empty() {
        return (0.0, 0.0);
    }
    let squares: f64 = samples.iter().map(|&s| (s as f64) * (s as f64)).sum();
    let peak = samples.iter().fold(0.0f32, |m, &s| m.max(s.abs()));
    ((squares / samples.len() as f64).sqrt(), peak)
}

/// Runs one request and writes the report and the WAV file.
#[allow(clippy::too_many_arguments)]
pub fn run(
    model_path: &str,
    text: &str,
    voice: &str,
    language: &str,
    instruction: &str,
    seed: u64,
    wav_path: &str,
    out: &mut dyn Write,
    resident: &dyn Fn() -> f64,
) -> Result<(), String> {
    writeln!(
        out,
        "=== Apx15B apxinf tts ===\nmodel          {model_path}\ntext           {text:?}\nvoice          {voice}\nlanguage       {language}\ninstruction    {instruction:?}\nseed           {seed}\nresident       {:.2} GiB at start",
        resident()
    )
    .map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;

    let started = Instant::now();
    let mut model = AutoModel::load_model(Device::Metal(0), model_path, &LoadOptions::default())
        .map_err(|e| e.to_string())?;
    writeln!(out, "load           {:.3} s, resident {:.2} GiB", started.elapsed().as_secs_f64(), resident())
        .map_err(|e| e.to_string())?;

    let contract = model.tts_mut().and_then(|tts| tts.contract()).map_err(|e| e.to_string())?;
    let request = TtsRequest {
        text,
        seed,
        sampling: TtsSampling {
            voice: Some(voice),
            language: Some(language),
            instruction: Some(instruction),
            ..TtsSampling::default()
        },
        extension: TtsExtension::None,
    };
    let spoken = Instant::now();
    let audio = model.synthesize(&request).map_err(|e| e.to_string())?;
    let seconds = spoken.elapsed().as_secs_f64();

    if audio.channels != 1 {
        return Err(format!("tts returned {} channels; the WAV writer is mono", audio.channels));
    }
    let (rms, peak) = level(&audio.samples);
    let clipped = audio.samples.iter().filter(|s| s.abs() > 1.0).count();
    let duration = audio.samples.len() as f64 / audio.sample_rate.max(1) as f64;
    writeln!(
        out,
        "sample rate    {} Hz (contract {})\naudio          {} samples, {:.3} s, complete {}\nlevel          rms {:.4}, peak {:.4}, {} samples outside [-1, 1]\nsynthesize     {:.3} s, {:.2}x realtime\nresident       {:.2} GiB",
        audio.sample_rate,
        contract.sample_rate,
        audio.samples.len(),
        duration,
        audio.complete,
        rms,
        peak,
        clipped,
        seconds,
        seconds / duration.max(1e-9),
        resident()
    )
    .map_err(|e| e.to_string())?;
    // A silent or empty waveform is a failed synthesis, not a short clip: the
    // file would look like speech to anything that only checks that it exists.
    if audio.samples.is_empty() || rms == 0.0 {
        return Err("tts produced no audible samples".into());
    }
    let bytes = wav(&audio.samples, audio.sample_rate);
    std::fs::write(wav_path, &bytes).map_err(|e| format!("cannot write {wav_path}: {e}"))?;
    writeln!(out, "wav            {} bytes -> {wav_path}", bytes.len()).map_err(|e| e.to_string())?;
    Ok(())
}

fn cstr(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

/// Runs one speech request and writes the report and the WAV file. Returns 0 on
/// success; a failure is written to the report as `APXINF FAILED: ...` followed
/// by `done`.
#[no_mangle]
pub extern "C" fn apx_tts_run(
    model_path: *const c_char,
    text: *const c_char,
    voice: *const c_char,
    language: *const c_char,
    instruction: *const c_char,
    seed: u64,
    wav_path: *const c_char,
    report_path: *const c_char,
    resident_gib: Option<extern "C" fn() -> f64>,
) -> c_int {
    let (Ok(model_path), Ok(text), Ok(voice), Ok(language), Ok(instruction), Ok(wav_path), Ok(path)) = (
        cstr(model_path),
        cstr(text),
        cstr(voice),
        cstr(language),
        cstr(instruction),
        cstr(wav_path),
        cstr(report_path),
    ) else {
        return 2;
    };
    let Ok(mut out) = OpenOptions::new().create(true).append(true).open(&path) else {
        return 2;
    };
    let resident = || resident_gib.map(|f| f()).unwrap_or(-1.0);
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run(&model_path, &text, &voice, &language, &instruction, seed, &wav_path, &mut out, &resident)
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
