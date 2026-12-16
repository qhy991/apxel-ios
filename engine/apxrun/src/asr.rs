//! One transcription request on a loaded ASR family, for the Apx15B iOS app.
//!
//! The family is a segment model: one 16 kHz mono WAV in, one transcript out.
//! The app resamples the audio it owns to the rate the family's contract
//! advertises, and this entry point rejects anything else rather than guessing,
//! so a mismatch surfaces as a failed request instead of as a transcript of the
//! wrong pitch. The transcript goes to its own file, because the app shows text
//! and the report is for a human reading the run.

use std::ffi::{c_char, CStr};
use std::fs::OpenOptions;
use std::io::Write;
use std::os::raw::c_int;
use std::time::Instant;

use apxinf_core::Device;
use apxinf_model::asr_trait::AsrRequest;
use apxinf_model::{AutoModel, LoadOptions};

/// Mono samples in `[-1, 1]` from a WAV, with the rate and channel count the
/// file actually holds so a mismatch can name them.
///
/// Two encodings are the ones this family's inputs arrive in: 16-bit PCM, which
/// the app's own recordings carry, and 32-bit IEEE float, which is the only
/// carrier that holds another tool's samples exactly. Requantizing the float
/// samples this reference-aligned run works from to integers, or writing them as
/// text, would not be the same samples.
///
/// The walk is over real chunks rather than a fixed 44-byte header: a file the
/// app wrote through AVAudioFile carries the same chunks in the same order, but
/// reading their declared sizes is what makes that an observation rather than
/// an assumption.
fn read_wav(path: &str) -> Result<(Vec<f32>, u32, u16, u16), String> {
    let bytes = std::fs::read(path).map_err(|e| format!("cannot read {path}: {e}"))?;
    let bad = |what: &str, got: String| format!("{path}: {what}, got {got}");
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(bad("not a RIFF/WAVE file", format!("{} bytes", bytes.len())));
    }
    let mut position = 12;
    let mut format: Option<(u16, u16, u32, u16)> = None;
    let mut audio: Option<(usize, usize)> = None;
    while position + 8 <= bytes.len() {
        let id = &bytes[position..position + 4];
        let size = u32::from_le_bytes(bytes[position + 4..position + 8].try_into().unwrap()) as usize;
        let body = position + 8;
        if body + size > bytes.len() {
            return Err(bad("a chunk runs past the end of the file", format!("{size} bytes at {body}")));
        }
        match id {
            b"fmt " => {
                if size < 16 {
                    return Err(bad("a format chunk shorter than 16 bytes", size.to_string()));
                }
                let audio_format = u16::from_le_bytes(bytes[body..body + 2].try_into().unwrap());
                let channels = u16::from_le_bytes(bytes[body + 2..body + 4].try_into().unwrap());
                let rate = u32::from_le_bytes(bytes[body + 4..body + 8].try_into().unwrap());
                let bits = u16::from_le_bytes(bytes[body + 14..body + 16].try_into().unwrap());
                format = Some((audio_format, channels, rate, bits));
            }
            b"data" => audio = Some((body, size)),
            _ => {}
        }
        position = body + size + size % 2;
    }
    let (audio_format, channels, rate, bits) =
        format.ok_or_else(|| bad("no format chunk", "none".into()))?;
    let (body, size) = audio.ok_or_else(|| bad("no audio data", "none".into()))?;
    // Decoded here, once the format is known: a file may carry its data chunk
    // ahead of its format chunk, so the walk cannot know how to read it.
    let data = &bytes[body..body + size];
    let samples = match (audio_format, bits) {
        (1, 16) => {
            if size % 2 != 0 {
                return Err(bad("a data chunk of an odd byte count", size.to_string()));
            }
            data.chunks_exact(2)
                .map(|pair| i16::from_le_bytes(pair.try_into().unwrap()) as f32 / 32768.0)
                .collect()
        }
        (3, 32) => {
            if size % 4 != 0 {
                return Err(bad(
                    "a data chunk that is not a whole number of 4-byte samples",
                    size.to_string(),
                ));
            }
            data.chunks_exact(4)
                .map(|quad| f32::from_le_bytes(quad.try_into().unwrap()))
                .collect()
        }
        _ => {
            return Err(bad(
                "a WAV that is neither 16-bit PCM nor 32-bit IEEE float",
                format!("format {audio_format}, {bits} bits"),
            ))
        }
    };
    Ok((samples, rate, channels, bits))
}

/// Root-mean-square level of the samples, in the units they are in.
fn level(samples: &[f32]) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    let squares: f64 = samples.iter().map(|&s| (s as f64) * (s as f64)).sum();
    (squares / samples.len() as f64).sqrt()
}

/// Runs one request, writes the transcript and the report.
pub fn run(
    model_path: &str,
    wav_path: &str,
    language: &str,
    text_path: &str,
    out: &mut dyn Write,
    resident: &dyn Fn() -> f64,
) -> Result<(), String> {
    writeln!(
        out,
        "=== Apx15B apxinf asr ===\nmodel          {model_path}\nwav            {wav_path}\nlanguage       {}",
        if language.is_empty() { "auto" } else { language }
    )
    .map_err(|e| e.to_string())?;
    out.flush().map_err(|e| e.to_string())?;

    let started = Instant::now();
    let mut model = AutoModel::load_model(Device::Metal(0), model_path, &LoadOptions::default())
        .map_err(|e| e.to_string())?;
    writeln!(out, "load           {:.3} s, resident {:.2} GiB", started.elapsed().as_secs_f64(), resident())
        .map_err(|e| e.to_string())?;

    let contract = model
        .asr_mut()
        .and_then(|asr| asr.contract())
        .map_err(|e| e.to_string())?;
    let (samples, rate, channels, _bits) = read_wav(wav_path)?;
    let duration = samples.len() as f64 / rate.max(1) as f64;
    writeln!(
        out,
        "sample rate    {rate} Hz (contract {} Hz), {channels} channel(s)\naudio          {} samples, {:.3} s, rms {:.4}\nrequested      {:.3} s of the {:.0} s the contract accepts",
        contract.sample_rate_hz,
        samples.len(),
        duration,
        level(&samples),
        duration,
        contract.max_seconds
    )
    .map_err(|e| e.to_string())?;
    if rate != contract.sample_rate_hz {
        return Err(format!(
            "the WAV is {rate} Hz but this family accepts only {} Hz; resample before calling",
            contract.sample_rate_hz
        ));
    }
    if channels != 1 {
        return Err(format!("the WAV holds {channels} channels; this family takes mono"));
    }

    let request = AsrRequest {
        samples: &samples,
        sample_rate: rate,
        language: if language.is_empty() { None } else { Some(language) },
    };
    let heard = Instant::now();
    let transcript = model
        .asr_mut()
        .and_then(|asr| asr.transcribe(&request))
        .map_err(|e| e.to_string())?;
    let seconds = heard.elapsed().as_secs_f64();

    // Token count always travels with the rate, so a reader can tell a short
    // transcript that was quick to decode from a decoder that never ran.
    let tokens = transcript.token_ids.len();
    writeln!(
        out,
        "transcribe     {seconds:.3} s, {tokens} tokens, {:.2} tokens/s, {:.2}x realtime\ncomplete       {}\ntext           {} bytes",
        if seconds > 0.0 { tokens as f64 / seconds } else { 0.0 },
        seconds / duration.max(1e-9),
        transcript.complete,
        transcript.text.len()
    )
    .map_err(|e| e.to_string())?;
    writeln!(out, "text value     {:?}", transcript.text).map_err(|e| e.to_string())?;
    writeln!(
        out,
        "text empty     {}",
        transcript.text.trim().is_empty()
    )
    .map_err(|e| e.to_string())?;
    if let Some(first) = transcript.token_ids.first() {
        writeln!(
            out,
            "token ids      {} (first {} last {})",
            tokens,
            first,
            transcript.token_ids[tokens - 1]
        )
        .map_err(|e| e.to_string())?;
    }
    std::fs::write(text_path, &transcript.text)
        .map_err(|e| format!("cannot write {text_path}: {e}"))?;
    writeln!(out, "transcript     {} bytes -> {text_path}", transcript.text.len())
        .map_err(|e| e.to_string())?;
    // A recognizer that returns nothing for audible audio is a failed request
    // to investigate, not an empty page in the app.
    if transcript.text.trim().is_empty() && level(&samples) > 1e-4 {
        return Err("asr produced no text for audio that is not silent".into());
    }
    Ok(())
}

fn cstr(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("null string".into());
    }
    Ok(unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned())
}

/// Runs one transcription and writes the transcript and the report. Returns 0
/// on success; a failure is written to the report as `APXINF FAILED: ...`
/// followed by `done`.
#[no_mangle]
pub extern "C" fn apx_asr_run(
    model_path: *const c_char,
    wav_path: *const c_char,
    language: *const c_char,
    text_path: *const c_char,
    report_path: *const c_char,
    resident_gib: Option<extern "C" fn() -> f64>,
) -> c_int {
    let (Ok(model_path), Ok(wav_path), Ok(language), Ok(text_path), Ok(path)) = (
        cstr(model_path),
        cstr(wav_path),
        cstr(language),
        cstr(text_path),
        cstr(report_path),
    ) else {
        return 2;
    };
    let Ok(mut out) = OpenOptions::new().create(true).append(true).open(&path) else {
        return 2;
    };
    let resident = || resident_gib.map(|f| f()).unwrap_or(-1.0);
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        run(&model_path, &wav_path, &language, &text_path, &mut out, &resident)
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

#[cfg(test)]
mod tests {
    use super::*;

    /// A WAV writer for the tests, in the shape the app writes.
    fn wav(samples: &[i16], rate: u32, channels: u16, bits: u16) -> Vec<u8> {
        let data = (samples.len() * 2) as u32;
        let mut out = Vec::new();
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&(36 + data).to_le_bytes());
        out.extend_from_slice(b"WAVEfmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&rate.to_le_bytes());
        out.extend_from_slice(&(rate * 2 * channels as u32).to_le_bytes());
        out.extend_from_slice(&(2 * channels).to_le_bytes());
        out.extend_from_slice(&bits.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&data.to_le_bytes());
        for sample in samples {
            out.extend_from_slice(&sample.to_le_bytes());
        }
        out
    }

    fn written(name: &str, bytes: &[u8]) -> std::path::PathBuf {
        let path = std::env::temp_dir().join(format!("apxrun-asr-{name}.wav"));
        std::fs::write(&path, bytes).unwrap();
        path
    }

    /// A 32-bit IEEE float WAV, the carrier that holds float samples as they are.
    fn float_wav(samples: &[f32], rate: u32, channels: u16) -> Vec<u8> {
        let data = (samples.len() * 4) as u32;
        let mut out = Vec::new();
        out.extend_from_slice(b"RIFF");
        out.extend_from_slice(&(36 + data).to_le_bytes());
        out.extend_from_slice(b"WAVEfmt ");
        out.extend_from_slice(&16u32.to_le_bytes());
        out.extend_from_slice(&3u16.to_le_bytes());
        out.extend_from_slice(&channels.to_le_bytes());
        out.extend_from_slice(&rate.to_le_bytes());
        out.extend_from_slice(&(rate * 4 * channels as u32).to_le_bytes());
        out.extend_from_slice(&(4 * channels).to_le_bytes());
        out.extend_from_slice(&32u16.to_le_bytes());
        out.extend_from_slice(b"data");
        out.extend_from_slice(&data.to_le_bytes());
        for sample in samples {
            out.extend_from_slice(&sample.to_le_bytes());
        }
        out
    }

    /// The float carrier reads back the samples themselves, which is what makes
    /// it the one a reference-aligned run passes: the reference computes its mel
    /// from float samples, and requantizing them to integers is a different clip.
    #[test]
    fn a_float_wav_reads_back_its_own_samples() {
        let values: Vec<f32> = (0..64).map(|index| (index as f32 - 32.0) / 37.0).collect();
        let path = written("float", &float_wav(&values, 16_000, 1));
        let (samples, rate, channels, bits) = read_wav(path.to_str().unwrap()).unwrap();
        assert_eq!((rate, channels, bits), (16_000, 1, 32));
        assert_eq!(samples, values);
    }

    /// An encoding this family has no samples for is refused with both halves of
    /// the format named, rather than read as if it were one of the two.
    #[test]
    fn an_encoding_this_family_cannot_read_is_named() {
        let path = written("other-bits", &wav(&[0, 1], 16_000, 1, 24));
        let error = read_wav(path.to_str().unwrap()).unwrap_err();
        assert!(
            error.contains("neither 16-bit PCM nor 32-bit IEEE float"),
            "{error}"
        );
    }

    #[test]
    fn samples_read_back_at_full_scale() {
        let path = written("scale", &wav(&[0, 32767, -32768, 1000], 16_000, 1, 16));
        let (samples, rate, channels, _) = read_wav(path.to_str().unwrap()).unwrap();
        assert_eq!((rate, channels), (16_000, 1));
        assert_eq!(samples[0], 0.0);
        assert!((samples[1] - 0.99997).abs() < 1e-4);
        assert_eq!(samples[2], -1.0);
        assert!((samples[3] - 0.030517578).abs() < 1e-6);
    }

    #[test]
    fn a_wrong_rate_or_a_second_channel_is_named() {
        let stereo = written("stereo", &wav(&[0, 0, 1, 1], 16_000, 2, 16));
        let (_, rate, channels, _) = read_wav(stereo.to_str().unwrap()).unwrap();
        assert_eq!((rate, channels), (16_000, 2));
        let wrong = written("wrong-rate", &wav(&[0], 44_100, 1, 16));
        let (_, rate, _, _) = read_wav(wrong.to_str().unwrap()).unwrap();
        assert_eq!(rate, 44_100);
    }

    #[test]
    fn a_malformed_file_is_rejected_by_name() {
        for (name, bytes, want) in [
            ("not-riff", b"WAVEyyyyyyyy".to_vec(), "not a RIFF/WAVE"),
            ("short", b"RIFF".to_vec(), "not a RIFF/WAVE"),
        ] {
            let path = written(name, &bytes);
            let error = read_wav(path.to_str().unwrap()).unwrap_err();
            assert!(error.contains(want), "{name}: {error}");
        }
        let mut truncated = wav(&[0, 1, 2], 16_000, 1, 16);
        truncated.truncate(truncated.len() - 2);
        let path = written("truncated", &truncated);
        let error = read_wav(path.to_str().unwrap()).unwrap_err();
        assert!(error.contains("runs past the end"), "{error}");
    }
}
