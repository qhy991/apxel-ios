//! Short local audio responses from the speech tensors in the pinned GGUF.
use super::{
    network::{Cache, Network, Tower},
    Model,
};
use apxinf_core::{Error, Result};
use apxinf_mlx::{
    Array as A,
    MlxDType::{BF16, F32},
};
use std::path::Path;

const BOOKS: usize = 12;
const VOCAB: usize = 2017;
const END: i32 = 2016;
type Frame = [i32; BOOKS];

// Fixed seed makes audio probes reproducible. This is used for sampling only.
struct Sampler(u32);
impl Sampler {
    fn next(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }
    fn pick(&mut self, mut scores: Vec<f32>, history: &[Frame], index: usize) -> i32 {
        let mut seen = [false; VOCAB];
        for frame in history.iter().rev().take(64) {
            seen[frame[index] as usize] = true;
        }
        for (score, seen) in scores.iter_mut().zip(seen) {
            if seen {
                *score = if *score < 0. {
                    *score * 1.2
                } else {
                    *score / 1.2
                };
            }
        }
        let best = scores.iter().copied().fold(f32::NEG_INFINITY, f32::max);
        for v in &mut scores {
            *v = ((*v - best) / 0.4).exp();
        }
        let mut point =
            self.next() as f64 / 4294967296.0 * scores.iter().map(|&v| v as f64).sum::<f64>();
        for (i, v) in scores.iter().enumerate() {
            point -= *v as f64;
            if point < 0. {
                return i as i32;
            }
        }
        END
    }
}

impl Network {
    fn frame(
        &self,
        h: &A,
        history: &[Frame],
        rng: &mut Sampler,
        active: &dyn Fn() -> bool,
    ) -> Result<Frame> {
        let projected = self
            .linear(h, "a.gen.code.proj_in")?
            .add(self.tensor("a.gen.code.proj_in.bias")?)?
            .reshape(&[BOOKS, 1024])?;
        let matrix = self.matrix("a.gen.code.embd")?;
        let mask = self.tensor("a.gen.code.mask_embd")?.reshape(&[1, 1024])?;
        let mut order: [usize; BOOKS] = std::array::from_fn(|i| i);
        for i in (1..BOOKS).rev() {
            order.swap(i, rng.next() as usize % (i + 1));
        }
        let mut codes = [-1; BOOKS];
        for group in order.chunks(4) {
            if !active() {
                return Err(Error::Contract("cancelled"));
            }
            let mut inputs = Vec::with_capacity(BOOKS);
            for (i, &code) in codes.iter().enumerate() {
                inputs.push(if code < 0 {
                    mask.clone()
                } else {
                    self.quant.rows(
                        matrix,
                        &A::from_i32(&self.stream, &[1], &[(i * VOCAB) as i32 + code])?,
                    )?
                });
            }
            let x = projected.add(&A::concat(&inputs.iter().collect::<Vec<_>>(), 0)?)?;
            let x = self.hidden(x, Tower::Depth, &mut Cache::default(), active)?;
            let mut logits = vec![];
            for &i in group {
                let norm = self
                    .tensor("a.gen.code.head_norm")?
                    .slice_axis(0, i, i + 1)?
                    .reshape(&[1024])?;
                let z = x.slice_axis(0, i, i + 1)?.fast_rms_norm(&norm, 1e-5)?;
                let mut head = matrix.clone();
                head.out = VOCAB;
                let bytes = VOCAB * head.kind.row_bytes(head.input);
                head.bytes = matrix.bytes.slice_axis(0, i * bytes, (i + 1) * bytes)?;
                logits.push(self.quant.matmul(&head, &z)?);
            }
            let values = A::concat(&logits.iter().collect::<Vec<_>>(), 0)?.to_f32_vec()?;
            for (&index, row) in group.iter().zip(values.chunks_exact(VOCAB)) {
                codes[index] = rng.pick(row.to_vec(), history, index);
            }
        }
        Ok(codes)
    }

    fn windows(
        &self,
        frames: &[Frame],
        state: &mut Synthesis,
        active: &dyn Fn() -> bool,
    ) -> Result<Vec<f32>> {
        let n = frames.len();
        if n == 0 {
            return Err(Error::Contract("empty voice response"));
        }
        let ids: Vec<_> = frames.iter().flatten().copied().collect();
        let codes = self
            .tensor("a.gen.wav.quant.first.codebook")?
            .take(&A::from_i32(&self.stream, &[ids.len()], &ids)?, 0)?
            .reshape(&[n, 48])?;
        let latent = codes
            .matmul(
                &self
                    .tensor("a.gen.wav.quant.first.out_proj")?
                    .transpose(&[1, 0])?,
            )?
            .add(self.tensor("a.gen.wav.quant.first.out_proj.bias")?)?;
        let x = self
            .linear(&latent, "a.gen.wav.tfm.in_proj")?
            .add(self.tensor("a.gen.wav.tfm.in_proj.bias")?)?;
        let x = x
            .reshape(&[n, 1, 512])?
            .broadcast_to(&[n, 6, 512])?
            .reshape(&[n * 6, 512])?;
        let x = self.hidden(x, Tower::Wave, &mut state.cache, active)?;
        let polar = self
            .linear(&x, "a.gen.wav.tfm.out_proj")?
            .add(self.tensor("a.gen.wav.tfm.out_proj.bias")?)?
            .cast(F32)?;
        let mag = polar.slice_axis(1, 0, 641)?.exp()?;
        let phase = polar.slice_axis(1, 641, 1282)?;
        let spectrum = A::concat(&[&mag.mul(&phase.cos()?)?, &mag.mul(&phase.sin()?)?], 1)?;
        spectrum.matmul(&state.basis)?.to_f32_vec()
    }
}

// Keep the decoder's causal context and the last three overlapping hops.
// A new batch starts 960 samples before the preceding windows end.
struct Synthesis {
    cache: Cache,
    basis: A,
    circle: Vec<(f32, f32)>,
    signal: Vec<f32>,
    envelope: Vec<f32>,
    first: bool,
}
impl Synthesis {
    fn new(net: &Network) -> Result<Self> {
        // Real inverse DFT via one Metal GEMM. The real DC and Nyquist
        // coefficients are singletons, all other bins have a conjugate.
        let mut basis = vec![0f32; 1282 * 1280];
        let circle: Vec<_> = (0..1280)
            .map(|j| (std::f32::consts::TAU * j as f32 / 1280.).sin_cos())
            .collect();
        for k in 0..641 {
            let scale = if k == 0 || k == 640 {
                1. / 1280.
            } else {
                2. / 1280.
            };
            for t in 0..1280 {
                let (s, c) = circle[(t * k) % 1280];
                basis[k * 1280 + t] = c * scale;
                basis[(641 + k) * 1280 + t] = -s * scale;
            }
        }
        Ok(Self {
            cache: Cache::default(),
            basis: A::from_f32(&net.stream, &[1282, 1280], &basis)?,
            circle,
            signal: vec![0.; 960],
            envelope: vec![0.; 960],
            first: true,
        })
    }

    fn overlap(&mut self, windows: &[f32], finish: bool) -> Result<Vec<f32>> {
        let count = windows.len() / 1280 * 320;
        self.signal.resize(count + 960, 0.);
        self.envelope.resize(count + 960, 0.);
        for (i, block) in windows.chunks_exact(1280).enumerate() {
            for (j, v) in block.iter().enumerate() {
                let w = 0.5 - 0.5 * self.circle[j].1;
                let index = i * 320 + j;
                self.signal[index] += v * w;
                self.envelope[index] += w * w;
            }
        }
        let start = if self.first { 480 } else { 0 };
        let stop = if finish { count + 480 } else { count };
        let mut pcm = Vec::with_capacity(stop - start);
        for i in start..stop {
            let v = self.signal[i] / self.envelope[i];
            if !v.is_finite() {
                return Err(Error::Contract("invalid voice sample"));
            }
            pcm.push(v.clamp(-1., 1.));
        }
        self.signal.drain(..count);
        self.envelope.drain(..count);
        self.first = false;
        Ok(pcm)
    }
}

impl Model {
    pub(super) fn speak(
        &mut self,
        path: &Path,
        text: &str,
        active: &dyn Fn() -> bool,
        mut send: impl FnMut(&[f32]) -> bool,
    ) -> Result<Vec<f32>> {
        if text.is_empty() || text.contains("<|") || text.len() > 512 {
            return Err(Error::Contract("invalid voice prompt"));
        }
        if self.net.matrix("a.gen.code.proj_in").is_err() {
            self.net.load_voice(path)?;
        }
        let language = if text.chars().any(|ch| ('一'..='鿿').contains(&ch)) {
            "Chinese"
        } else {
            "American English"
        };
        let prompt = format!(
            "<|startoftext|><|im_start|>system\nPerform TTS in {language} using a female voice.<|im_end|>\n\
             <|im_start|>user\n{text}<|im_end|>\n<|im_start|>assistant\n<think></think><|audio_start|>"
        );
        let ids = self
            .tokenizer
            .encode_with_special_tokens(&prompt, false)
            .map_err(|_| Error::Contract("voice prompt"))?;
        if ids.last() != Some(&125012) {
            return Err(Error::Contract("audio marker"));
        }
        let net = &self.net;
        let mut x = net.embed(&ids)?;
        let mut cache = Cache::default();
        let mut frames = Vec::new();
        let mut rng = Sampler(314159);
        let mut synthesis = Synthesis::new(net)?;
        let mut rendered = 0;
        let mut pcm = Vec::new();
        cache.reserve(ids.len(), 75);
        for _ in 0..75 {
            if !active() {
                return Err(Error::Contract("cancelled"));
            }
            let hidden = net.hidden(x, Tower::Text, &mut cache, active)?;
            let codes = net.frame(&hidden, &frames, &mut rng, active)?;
            if codes.contains(&END) {
                break;
            }
            let rows: Vec<_> = codes
                .iter()
                .enumerate()
                .map(|(i, c)| *c + (i * VOCAB) as i32)
                .collect();
            x = net
                .quant
                .rows(
                    net.matrix("a.gen.code.out_embd")?,
                    &A::from_i32(&net.stream, &[BOOKS], &rows)?,
                )?
                .cast(F32)?
                .sum(&[0], true)?
                .cast(BF16)?;
            frames.push(codes);
            if frames.len() - rendered == 8 {
                let windows = net.windows(&frames[rendered..], &mut synthesis, active)?;
                let part = synthesis.overlap(&windows, false)?;
                if !active() || !send(&part) {
                    return Err(Error::Contract("cancelled"));
                }
                pcm.extend(part);
                rendered = frames.len();
            }
        }
        if frames.is_empty() {
            return Err(Error::Contract("no speech frames"));
        }
        let tail = if rendered == frames.len() {
            Vec::new()
        } else {
            net.windows(&frames[rendered..], &mut synthesis, active)?
        };
        let part = synthesis.overlap(&tail, true)?;
        if !active() || !send(&part) {
            return Err(Error::Contract("cancelled"));
        }
        pcm.extend(part);
        Ok(pcm)
    }
}

#[cfg(test)]
#[test]
#[ignore = "requires verified GGUF weights and Apple GPU"]
fn voice_roundtrip() {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut model = Model::open(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf")).unwrap();
    let proj = dir.join("mmproj-LFM3-Omni-2B-Q4_K_M.gguf");
    for (sentence, keyword) in [("The sky is blue.", "blue"), ("今天的天空是蓝色的。", "蓝")]
    {
        let mut chunks = Vec::new();
        let wav = model
            .speak(&proj, sentence, &|| true, |part| {
                chunks.push(part.to_vec());
                true
            })
            .unwrap();
        assert!(chunks.len() > 1);
        assert_eq!(chunks.concat(), wav);
        assert_eq!(wav.len() % 1920, 0);
        eprintln!(
            "audio samples {} peak {}",
            wav.len(),
            wav.iter().map(|v| v.abs()).fold(0f32, f32::max)
        );
        let encoded = wav_bytes(&wav);
        assert_eq!(encoded.len(), 44 + wav.len() * 2);
        assert!(wav.len() <= 144000);
        let pcm: Vec<u8> = wav
            .chunks_exact(3)
            .flat_map(|v| {
                [v[0], (v[1] + v[2]) * 0.5]
                    .into_iter()
                    .flat_map(f32::to_le_bytes)
            })
            .collect();
        let answer = std::cell::RefCell::new(String::new());
        model
            .request(
                &proj,
                "",
                &[],
                &[],
                &pcm,
                48,
                if keyword == "蓝" { 2 } else { 1 },
                |piece| {
                    answer.borrow_mut().push_str(piece.unwrap_or_default());
                    true
                },
            )
            .unwrap();
        let text = answer.into_inner();
        eprintln!("transcript {text}");
        assert!(text.to_lowercase().contains(keyword));
    }
}

// Return a mono 24 kHz PCM16 WAV in one callback. Nothing is written to disk.
fn wav_bytes(samples: &[f32]) -> Vec<u8> {
    let bytes = (samples.len() * 2) as u32;
    let mut out = Vec::with_capacity(44 + bytes as usize);
    out.extend(b"RIFF");
    out.extend((bytes + 36).to_le_bytes());
    out.extend(b"WAVEfmt ");
    out.extend(16u32.to_le_bytes());
    out.extend(1u16.to_le_bytes());
    out.extend(1u16.to_le_bytes());
    out.extend(24000u32.to_le_bytes());
    out.extend(48000u32.to_le_bytes());
    out.extend(2u16.to_le_bytes());
    out.extend(16u16.to_le_bytes());
    out.extend(b"data");
    out.extend(bytes.to_le_bytes());
    for &v in samples {
        out.extend(((v * 32767.).round() as i16).to_le_bytes());
    }
    out
}

use std::ffi::{c_char, c_void, CStr};
#[no_mangle]
unsafe extern "C" fn apx_omni_voice(
    s: *mut super::Session,
    w: *const c_char,
    p: *const c_char,
    text: *const c_char,
    callback: super::Callback,
    ctx: *mut c_void,
) -> i32 {
    generate(s, w, p, text, callback, ctx, false)
}

#[no_mangle]
unsafe extern "C" fn apx_omni_voice_stream(
    s: *mut super::Session,
    w: *const c_char,
    p: *const c_char,
    text: *const c_char,
    callback: super::Callback,
    ctx: *mut c_void,
) -> i32 {
    generate(s, w, p, text, callback, ctx, true)
}

unsafe fn generate(
    s: *mut super::Session,
    w: *const c_char,
    p: *const c_char,
    text: *const c_char,
    callback: super::Callback,
    ctx: *mut c_void,
    stream: bool,
) -> i32 {
    if p.is_null() || text.is_null() || super::apx_omni_prepare(s, w) != 0 {
        return 2;
    }
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(
        || -> std::result::Result<(), i32> {
            let model = (*s).0.as_mut().ok_or(2)?;
            let path = Path::new(CStr::from_ptr(p).to_str().map_err(|_| 2)?);
            let text = CStr::from_ptr(text).to_str().map_err(|_| 4)?;
            let active = || callback(std::ptr::null(), 0, ctx);
            if !active() {
                return Err(1);
            }
            let mut stopped = false;
            let pcm = model.speak(path, text, &active, |part| {
                if !stream {
                    return true;
                }
                stopped = !callback(part.as_ptr().cast(), std::mem::size_of_val(part), ctx);
                !stopped
            });
            if stopped {
                return Err(1);
            }
            if !active() {
                return Err(1);
            }
            let pcm = super::checked(pcm, 5)?;
            if stream {
                return Ok(());
            }
            let wav = wav_bytes(&pcm);
            if !callback(wav.as_ptr().cast(), wav.len(), ctx) {
                return Err(1);
            }
            Ok(())
        },
    ))
    .unwrap_or(Err(5))
    .err()
    .unwrap_or(0)
}

#[test]
fn overlap_crosses_batch_boundaries() -> Result<()> {
    let net = Network::new()?;
    let frames: Vec<f32> = (0..1280 * 96)
        .map(|i| ((i * 7 % 31) as f32 - 15.) * 0.001)
        .collect();
    let mut state = Synthesis::new(&net)?;
    let full = state.overlap(&frames, true)?;
    for split in [6, 48, 90, 96] {
        let mut state = Synthesis::new(&net)?;
        let mut parts = state.overlap(&frames[..1280 * split], false)?;
        parts.extend(state.overlap(&frames[1280 * split..], true)?);
        assert_eq!(parts.len(), 96 * 320);
        assert!(parts == full);
    }
    Ok(())
}

#[test]
#[ignore = "requires verified GGUF weights and Apple GPU"]
fn long_recording_with_compact_followup() {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut model = Model::open(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf")).unwrap();
    let proj = dir.join("mmproj-LFM3-Omni-2B-Q4_K_M.gguf");
    // Put a spoken phrase across the 5.12 s boundary, then add silence
    // to exercise the full recording limit without an external fixture.
    let samples = model
        .speak(&proj, "The sky is blue.", &|| true, |_| true)
        .unwrap();
    let mut audio = vec![0u8; 16_000 * 30 * 4];
    let start = 16_000 * 5 * 4 - samples.len() / 3 * 4;
    for (src, dst) in samples
        .chunks_exact(3)
        .zip(audio[start..].chunks_exact_mut(8))
    {
        dst[..4].copy_from_slice(&src[0].to_le_bytes());
        dst[4..].copy_from_slice(&((src[1] + src[2]) * 0.5).to_le_bytes());
    }
    let ask = |model: &mut Model| {
        let output = std::cell::RefCell::new(String::new());
        model
            .ask(
                &proj,
                "Which color is mentioned? Answer in one word.",
                &[],
                &[],
                &audio,
                12,
                |piece| {
                    output.borrow_mut().push_str(piece.unwrap_or_default());
                    true
                },
            )
            .unwrap();
        output.into_inner().to_lowercase()
    };
    let baseline = ask(&mut model);
    assert!(baseline.contains("blue"), "{baseline}");
    model.audio = None;
    model.compact_prefix = true;
    // A cancelled/different recording must not contaminate this prefix.
    let mut previous = audio[..352_000].to_vec();
    previous[0..4].copy_from_slice(&1f32.to_le_bytes());
    model.stage(&proj, &[], &previous, &|| true).unwrap();
    for end in (352_000..audio.len()).step_by(327_680) {
        model.stage(&proj, &[], &audio[..end], &|| true).unwrap();
    }
    assert_eq!(baseline, ask(&mut model));
    assert!(model.prefix.is_some());
    for _ in 0..2 {
        assert!(ask(&mut model).contains("blue"));
    }
}
