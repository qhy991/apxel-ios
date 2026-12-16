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

    fn wave(&self, frames: &[Frame], active: &dyn Fn() -> bool) -> Result<Vec<f32>> {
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
        let x = self.hidden(x, Tower::Wave, &mut Cache::default(), active)?;
        let polar = self
            .linear(&x, "a.gen.wav.tfm.out_proj")?
            .add(self.tensor("a.gen.wav.tfm.out_proj.bias")?)?
            .cast(F32)?;
        let mag = polar.slice_axis(1, 0, 641)?.exp()?;
        let phase = polar.slice_axis(1, 641, 1282)?;
        let spectrum = A::concat(&[&mag.mul(&phase.cos()?)?, &mag.mul(&phase.sin()?)?], 1)?;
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
        let windows = spectrum
            .matmul(&A::from_f32(&self.stream, &[1282, 1280], &basis)?)?
            .to_f32_vec()?;
        let mut samples = vec![0.; n * 1920 + 960];
        let mut envelope = vec![0.; samples.len()];
        for (i, block) in windows.chunks_exact(1280).enumerate() {
            for (j, v) in block.iter().enumerate() {
                let w = 0.5 - 0.5 * circle[j].1;
                let index = i * 320 + j;
                samples[index] += v * w;
                envelope[index] += w * w;
            }
        }
        let mut pcm = Vec::with_capacity(n * 1920);
        for i in 480..480 + n * 1920 {
            let v = samples[i] / envelope[i];
            if !v.is_finite() {
                return Err(Error::Contract("invalid voice sample"));
            }
            pcm.push(v.clamp(-1., 1.));
        }
        Ok(pcm)
    }
}

impl Model {
    pub(super) fn speak(
        &mut self,
        path: &Path,
        text: &str,
        active: &dyn Fn() -> bool,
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
        }
        net.wave(&frames, active)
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
        let wav = model.speak(&proj, sentence, &|| true).unwrap();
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
            .ask(
                &proj,
                if keyword == "蓝" {
                    "请逐字转写录音中的中文，不要翻译。"
                } else {
                    "Transcribe the recording."
                },
                &[],
                &[],
                &pcm,
                48,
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
            let pcm = model.speak(path, text, &active);
            if !active() {
                return Err(1);
            }
            let wav = wav_bytes(&super::checked(pcm, 5)?);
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
