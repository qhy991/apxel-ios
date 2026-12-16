//! LFM3-Omni Q4_K_M. The app verifies the exact checkpoint before opening it.
//! All arrays and kernel objects live on Apxel's single ApxInf engine thread.
use apxinf_core::{Error, Result};
use apxinf_mlx::{
    fusions::{CausalDepthwiseConv, HalfSplitRope, MropeHalfSplitRope},
    kquant::{KQuant, KQuantKernels, QMatrix},
    Array as A,
    MlxDType::{BF16, F16, F32},
    Stream,
};
use std::{collections::HashMap, path::Path};

pub(super) struct Network {
    pub stream: Stream,
    pub(super) quant: KQuantKernels,
    ffn: super::fused::FeedForward,
    decode: super::fused::Decode,
    matrices: HashMap<String, QMatrix>,
    dense: HashMap<String, A>,
    conv: CausalDepthwiseConv,
    projections: super::fused::Projections,
    text_qk: super::fused::QkRope,
    speech_rope: HalfSplitRope,
    wave_rope: HalfSplitRope,
    audio_rope: HalfSplitRope,
    vision_rope: MropeHalfSplitRope,
}
#[derive(Clone, Default)]
struct State {
    history: Option<A>,
    kv: Option<(A, A)>,
}
#[derive(Clone, Default)]
pub(super) struct Cache {
    layers: [State; 24],
    offset: usize,
    local_origin: usize,
    capacity: usize,
}

// Only the immutable attachment prefix is eligible. Active decode and
// convolution history stay in BF16, with no repeated quantization on reuse.
pub(super) struct MediaPrefix {
    base: Cache,
    packed: Vec<(usize, [A; 3], [A; 3])>,
}
impl MediaPrefix {
    pub fn resume(&self) -> Result<Cache> {
        let mut cache = self.base.clone();
        let unpack = |[bytes, scales, biases]: &[A; 3]| bytes.dequantize(scales, biases, 64, 8);
        for (i, k, v) in &self.packed {
            cache.layers[*i].kv = Some((unpack(k)?, unpack(v)?));
        }
        Ok(cache)
    }
}

impl Cache {
    pub fn reserve(&mut self, prompt_rows: usize, limit: usize) {
        self.capacity = self.offset + prompt_rows + limit;
    }

    // After saving the media snapshot, the next token needs only 255 past
    // keys on sliding layers. Keep RoPE positions absolute on every layer.
    pub fn compact_for_decode(&mut self) -> Result<()> {
        if self.offset <= 256 || self.local_origin != 0 {
            return Ok(());
        }
        self.local_origin = self.offset - 255;
        for layer in self.layers.iter_mut().step_by(4) {
            if let Some((key, value)) = &mut layer.kv {
                let compact = |a: &A| {
                    a.slice_axis(2, self.local_origin, self.capacity)?
                        .contiguous()
                };
                *key = compact(key)?;
                *value = compact(value)?;
            }
        }
        Ok(())
    }

    // Only called after the first, full prefill. The snapshot ends before any
    // question text. MLX slices share storage and updates return new arrays.
    pub fn prefix(&self, end: usize, compact: bool) -> Result<MediaPrefix> {
        if end == 0 || end > self.offset {
            return Err(Error::Contract("invalid Omni media boundary"));
        }
        let mut snapshot = Self::default();
        snapshot.offset = end;
        for (layer, dst) in self.layers.iter().zip(&mut snapshot.layers) {
            if let Some((k, v)) = &layer.kv {
                let snapshot = |a: &A| {
                    let view = a.slice_axis(2, 0, end)?;
                    if self.offset > 256 {
                        view.contiguous()
                    } else {
                        Ok(view)
                    }
                };
                dst.kv = Some((snapshot(k)?, snapshot(v)?));
            }
            if let Some(bx) = &layer.history {
                // A view would keep the entire prompt activation alive.
                dst.history = Some(bx.slice_axis(0, end.saturating_sub(6), end)?.copy()?);
            }
        }
        let mut packed = Vec::new();
        if compact && end >= 256 {
            let mut pending = Vec::new();
            for (i, layer) in snapshot.layers.iter_mut().enumerate() {
                if let Some((k, v)) = layer.kv.take() {
                    let key = k.quantize(64, 8)?;
                    let value = v.quantize(64, 8)?;
                    pending.extend(key.iter().chain(value.iter()).cloned());
                    packed.push((i, key, value));
                }
            }
            // Force evaluation so the snapshot doesn't retain its BF16 sources.
            if let Some(first) = pending.first() {
                first.stream().eval(&pending)?;
            }
        }
        Ok(MediaPrefix {
            base: snapshot,
            packed,
        })
    }
}

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Tower {
    Text,
    Vision,
    Audio,
    Depth,
    Wave,
}
use Tower::*;

struct Positions {
    ids: A,
    freq: A,
    local_freq: Option<A>,
    selector: Option<A>,
    mask: Option<A>,
    causal: Option<A>,
    base: usize,
    capacity: usize,
    index: Option<A>,
    local_index: Option<(usize, A)>,
}
impl Network {
    pub fn new() -> Result<Self> {
        let stream = Stream::metal(0)?;
        Ok(Self {
            quant: KQuantKernels::new(&stream)?,
            ffn: super::fused::FeedForward::new(&stream)?,
            decode: super::fused::Decode::new(&stream)?,
            conv: CausalDepthwiseConv::new(&stream)?,
            projections: super::fused::Projections::new(&stream)?,
            text_qk: super::fused::QkRope::new(&stream)?,
            speech_rope: HalfSplitRope::new(&stream, 32)?,
            wave_rope: HalfSplitRope::new(&stream, 64)?,
            audio_rope: HalfSplitRope::new(&stream, 96)?,
            vision_rope: MropeHalfSplitRope::new(&stream, 64)?,
            stream,
            matrices: HashMap::new(),
            dense: HashMap::new(),
        })
    }

    pub fn load(&mut self, path: &Path, media: bool) -> Result<()> {
        self.load_tensors(path, media, false)
    }
    pub fn load_voice(&mut self, path: &Path) -> Result<()> {
        self.load_tensors(path, true, true)
    }
    fn load_tensors(&mut self, path: &Path, media: bool, voice: bool) -> Result<()> {
        let index = apxinf_loader::gguf::index(path).map_err(Error::Other)?;
        let (bytes, _) = A::map_file(&self.stream, path, 0, index.mmap.len() as u64)?;
        for t in &index.tensors {
            if t.name.starts_with("a.gen.") != voice {
                continue;
            }
            let key = t
                .name
                .strip_suffix(".weight")
                .unwrap_or(&t.name)
                .to_string();
            if let Some(kind) = KQuant::from_ggml(t.ggml_type) {
                let (input, out) = match t.ne.as_slice() {
                    [i, o] => (*i, *o),
                    [1024, 2017, 12] if key == "a.gen.code.embd" => (1024, 2017 * 12),
                    _ => return Err(Error::Contract("expected a matrix")),
                };
                if input % 256 != 0 || input > 131072 || out > 131072 {
                    return Err(Error::Contract("bad matrix shape"));
                }
                let size = out * kind.row_bytes(input);
                index.bytes(t, size).map_err(Error::Other)?;
                self.matrices.insert(
                    key,
                    QMatrix {
                        kind,
                        out,
                        input,
                        bytes: bytes.slice_axis(0, t.start, t.start + size)?,
                    },
                );
            } else {
                let dtype = match t.ggml_type {
                    0 => F32,
                    1 => F16,
                    _ => return Err(Error::Contract("unsupported tensor")),
                };
                let dims: Vec<_> = t.ne.iter().rev().copied().collect();
                let n = dims
                    .iter()
                    .try_fold(dtype.size_in_bytes(), |a, &b| a.checked_mul(b))
                    .ok_or(Error::Contract("size overflow"))?;
                let a = A::from_bytes(
                    &self.stream,
                    &dims,
                    dtype,
                    index.bytes(t, n).map_err(Error::Other)?,
                )?;
                self.dense.insert(key, a.cast(BF16)?);
            }
        }
        self.matrix(if voice {
            "a.gen.code.proj_in"
        } else if media {
            "mm.0"
        } else {
            "token_embd"
        })?;
        Ok(())
    }
    pub(super) fn matrix(&self, k: &str) -> Result<&QMatrix> {
        self.matrices
            .get(k)
            .ok_or_else(|| Error::Other(format!("missing {k}")))
    }
    pub fn tensor(&self, k: &str) -> Result<&A> {
        self.dense
            .get(k)
            .ok_or_else(|| Error::Other(format!("missing {k}")))
    }
    pub fn linear(&self, x: &A, k: &str) -> Result<A> {
        if x.shape()[0] == 1 {
            return self.decode.apply(self.matrix(k)?, x);
        }
        self.quant.matmul(self.matrix(k)?, x)
    }
    pub fn norm(&self, x: &A, k: &str) -> Result<A> {
        x.fast_rms_norm(self.tensor(k)?, 1e-5)
    }
    pub fn embed(&self, ids: &[u32]) -> Result<A> {
        let ids: Vec<i32> = ids.iter().map(|&v| v as i32).collect();
        self.quant.rows(
            self.matrix("token_embd")?,
            &A::from_i32(&self.stream, &[ids.len()], &ids)?,
        )
    }
    fn positions(&self, tower: Tower, n: usize, base: usize) -> Result<Positions> {
        let s = &self.stream;
        let freq = |size: usize, theta: f32, count: usize| {
            A::from_f32(
                s,
                &[size],
                &(0..size)
                    .map(|i| {
                        if i < count {
                            theta.powf(-(i as f32) / size as f32)
                        } else {
                            0.
                        }
                    })
                    .collect::<Vec<_>>(),
            )
        };
        if tower == Vision {
            let side = match n {
                144 => 12,
                256 => 16,
                576 => 24,
                _ => return Err(Error::Contract("invalid patch grid")),
            };
            // Raster order. Each half of a rotary pair uses the same spatial axis.
            let mut ids = vec![0; 3 * n];
            for i in 0..n {
                ids[i] = (i / side) as i32;
                ids[n + i] = (i % side) as i32
            }
            let f = freq(16, 1e6, 16)?;
            return Ok(Positions {
                ids: A::from_i32(s, &[3, 1, n], &ids)?,
                freq: A::concat(&[&f, &f], 0)?,
                selector: Some(A::from_i32(s, &[32], &[[0; 16], [1; 16]].concat())?),
                local_freq: None,
                mask: None,
                causal: None,
                base: 0,
                capacity: 0,
                index: None,
                local_index: None,
            });
        }
        let ids = A::from_i32(
            s,
            &[1, n],
            &(base as i32..(base + n) as i32).collect::<Vec<_>>(),
        )?;
        let window = match tower {
            Audio => 32,
            Wave => 30,
            _ => 256,
        };
        // A resumed prompt has n query rows but base+n keys. Row zero
        // can see every media token and its own key, never a future question token.
        // The codec and microphone encoders keep only the causal history
        // visible to the next row. Rotary IDs above remain absolute.
        let base = if matches!(tower, Audio | Wave) {
            base.min(32)
        } else {
            base
        };
        let end = base + n;
        let band = |width: usize| {
            let values = (0..n * end)
                .map(|i| {
                    let query = base + i / end;
                    let key = i % end;
                    if key > query || key + width <= query {
                        f32::NEG_INFINITY
                    } else {
                        0.
                    }
                })
                .collect::<Vec<_>>();
            A::from_f32(s, &[n, end], &values)?.cast(BF16)
        };
        let causal = if n > 1 && base > 0 {
            Some(band(end)?)
        } else {
            None
        };
        let mask = if (n > 1 || matches!(tower, Audio | Wave)) && end > window {
            Some(band(window)?)
        } else {
            causal.clone()
        };
        let (freq, local_freq) = if tower == Depth {
            (freq(16, 1e6, 16)?, None)
        } else if tower == Wave {
            (freq(32, 1e6, 32)?, None)
        } else if tower == Audio {
            (freq(48, 1e6, 48)?, None)
        } else {
            (freq(64, 1e6, 32)?, Some(freq(64, 1e4, 64)?))
        };
        Ok(Positions {
            ids,
            freq,
            local_freq,
            selector: None,
            mask,
            causal,
            base,
            capacity: 0,
            index: None,
            local_index: None,
        })
    }

    fn attention(
        &self,
        x: &A,
        b: &str,
        tower: Tower,
        pos: &Positions,
        local: bool,
        state: &mut State,
    ) -> Result<A> {
        let (h, kv, d) = match tower {
            Text => (16, 4, 128),
            Vision => (16, 8, 64),
            Audio => (8, 4, 96),
            Depth => (32, 8, 32),
            Wave => (8, 2, 64),
        };
        let n = x.shape()[0];
        let project = |suffix: &str| self.linear(x, &format!("{b}.attn_{suffix}"));
        let layout = |a: A, heads: usize| a.reshape(&[1, n, heads, d])?.transpose(&[0, 2, 1, 3]);
        let (q, k, values, gate) = if tower == Text && n == 1 {
            let w = |suffix: &str| self.matrix(&format!("{b}.attn_{suffix}"));
            let [q, k, v, g] = self
                .projections
                .apply(x, [w("q")?, w("k")?, w("v")?, w("gate")?])?;
            (q, k, v, Some(g))
        } else {
            (project("q")?, project("k")?, project("v")?, None)
        };
        let qw = self.tensor(&format!("{b}.attn_q_norm"))?;
        let kw = self.tensor(&format!("{b}.attn_k_norm"))?;
        let (q, mut k) = if tower == Text {
            let freq = if local {
                pos.local_freq.as_ref().unwrap()
            } else {
                &pos.freq
            };
            self.text_qk.apply(&q, &k, qw, kw, &pos.ids, freq)?
        } else {
            let rotate = |a: A, w: &A, heads: usize| {
                let y = layout(a, heads)?.fast_rms_norm(w, 1e-5)?;
                if tower == Depth {
                    self.speech_rope.call(&y, &pos.ids, &pos.freq)
                } else if tower == Wave {
                    self.wave_rope.call(&y, &pos.ids, &pos.freq)
                } else if tower == Audio {
                    self.audio_rope.call(&y, &pos.ids, &pos.freq)
                } else {
                    self.vision_rope
                        .call(&y, &pos.ids, &pos.freq, pos.selector.as_ref().unwrap())
                }
            };
            (rotate(q, qw, h)?, rotate(k, kw, kv)?)
        };
        let mut v = layout(values, kv)?;
        if tower == Text {
            let (origin, index) = match (&pos.local_index, local) {
                (Some((start, index)), true) => (*start, Some(index)),
                _ => (0, pos.index.as_ref()),
            };
            let base = pos.base - origin;
            let end = base + n;
            let start = if local && n == 1 {
                end.saturating_sub(256)
            } else {
                0
            };
            let append = |prev: Option<&A>, rows: &A| -> Result<A> {
                if let (Some(buf), Some(index)) = (prev, index) {
                    if buf.shape()[2] >= end {
                        // MLX can donate an unaliased buffer. A shared media
                        // snapshot has only base rows and never takes this branch.
                        return buf.slice_update(rows, index, &[2]);
                    }
                }
                let joined = if let Some(buf) = prev {
                    A::concat(&[&buf.slice_axis(2, 0, base)?, rows], 2)?
                } else {
                    rows.clone()
                };
                if pos.capacity > origin + end {
                    joined.pad(&[0; 4], &[0, 0, pos.capacity - origin - end, 0])
                } else {
                    Ok(joined)
                }
            };
            let prev = state.kv.take();
            let keys = append(prev.as_ref().map(|pair| &pair.0), &k)?;
            let values = append(prev.as_ref().map(|pair| &pair.1), &v)?;
            k = keys.slice_axis(2, start, end)?;
            v = values.slice_axis(2, start, end)?;
            state.kv = Some((keys, values));
        } else if matches!(tower, Audio | Wave) {
            if let Some((keys, values)) = state.kv.take() {
                k = A::concat(&[&keys, &k], 2)?;
                v = A::concat(&[&values, &v], 2)?;
            }
            let end = k.shape()[2];
            let start = end.saturating_sub(32);
            state.kv = Some((
                k.slice_axis(2, start, end)?.contiguous()?,
                v.slice_axis(2, start, end)?.contiguous()?,
            ));
        }
        let mask = if local || matches!(tower, Audio | Wave) {
            pos.mask.as_ref()
        } else {
            pos.causal.as_ref()
        };
        let mut y = q
            .sdpa(
                &k,
                &v,
                1. / (d as f32).sqrt(),
                !matches!(tower, Vision | Depth) && n > 1 && mask.is_none(),
                mask,
            )?
            .transpose(&[0, 2, 1, 3])?
            .reshape(&[n, h, d])?;
        if matches!(tower, Text | Depth | Wave) {
            y = y.mul(
                &match gate {
                    Some(g) => g,
                    None => project("gate")?,
                }
                .sigmoid()?
                .reshape(&[n, h, 1])?,
            )?;
        }
        let out = if tower == Text {
            "attn_output"
        } else {
            "attn_out"
        };
        self.linear(&y.reshape(&[n, h * d])?, &format!("{b}.{out}"))
    }

    fn convolution(&self, x: &A, b: &str, tower: Tower, state: &mut State) -> Result<A> {
        let (input, kernel, out) = match tower {
            Text => ("shortconv.in_proj", "shortconv.conv", "shortconv.out_proj"),
            Depth => return Err(Error::Contract("unexpected codec convolution")),
            Audio | Wave => ("conv_pw1", "conv_dw", "conv_pw2"),
            Vision => ("conv2d_in_proj", "conv2d_spatial", "conv2d_out_proj"),
        };
        let (n, d) = (x.shape()[0], x.shape()[1]);
        let parts = self.linear(x, &format!("{b}.{input}"))?;
        let mut bx = parts
            .slice_axis(1, 0, d)?
            .mul(&parts.slice_axis(1, 2 * d, 3 * d)?)?;
        let w = self.tensor(&format!("{b}.{kernel}"))?;
        let y = if tower == Vision {
            let side = match n {
                144 => 12,
                256 => 16,
                576 => 24,
                _ => return Err(Error::Contract("invalid patch grid")),
            };
            bx.reshape(&[1, side, side, d])?
                .conv2d(&w.transpose(&[0, 2, 3, 1])?, [1; 2], [1; 2], [1; 2], d)?
                .reshape(&[n, d])?
        } else {
            if let Some(prev) = state.history.take() {
                let end = prev.shape()[0];
                let history = prev.slice_axis(0, end.saturating_sub(w.shape()[1] - 1), end)?;
                bx = A::concat(&[&history, &bx], 0)?
            }
            let len = bx.shape()[0];
            let taps = w.shape()[1];
            if tower == Text {
                state.history = Some(bx.clone())
            } else {
                state.history = Some(
                    bx.slice_axis(0, len.saturating_sub(taps - 1), len)?
                        .copy()?,
                );
            }
            self.conv
                .call(&bx.reshape(&[1, len, d])?, &w.reshape(&[d, taps, 1])?)?
                .reshape(&[len, d])?
                .slice_axis(0, len - n, len)?
        };
        self.linear(
            &parts.slice_axis(1, d, 2 * d)?.mul(&y)?,
            &format!("{b}.{out}"),
        )
    }
    pub fn run(
        &self,
        x: A,
        tower: Tower,
        cache: &mut Cache,
        active: &dyn Fn() -> bool,
    ) -> Result<A> {
        let x = self.hidden(x, tower, cache, active)?;
        if tower == Text {
            self.linear(&x, "token_embd")
        } else {
            Ok(x)
        }
    }

    pub fn hidden(
        &self,
        mut x: A,
        tower: Tower,
        cache: &mut Cache,
        active: &dyn Fn() -> bool,
    ) -> Result<A> {
        let (prefix, layers) = match tower {
            Text => ("", 24),
            Vision => ("v.", 14),
            Audio => ("a.", 17),
            Depth => ("a.gen.code.", 3),
            Wave => ("a.gen.wav.tfm.", 8),
        };
        let n = x.shape()[0];
        let mut pos = self.positions(tower, n, cache.offset)?;
        if tower == Text {
            pos.capacity = cache.capacity;
            if cache.local_origin != 0 {
                if n != 1 {
                    return Err(Error::Contract("compacted KV is decode-only"));
                }
                let index = A::from_i32(
                    &self.stream,
                    &[1],
                    &[(cache.offset - cache.local_origin) as i32],
                )?;
                pos.local_index = Some((cache.local_origin, index));
            }
            if n == 1 {
                pos.index = Some(pos.ids.reshape(&[1])?);
            }
        }
        for i in 0..layers {
            let b = format!("{prefix}blk.{i}");
            let state = &mut cache.layers[i];
            let (ln1, ln2) = if tower == Text {
                ("attn_norm", "ffn_norm")
            } else {
                ("ln1", "ln2")
            };
            let z = self.norm(&x, &format!("{b}.{ln1}"))?;
            let mut y = if self.matrices.contains_key(&format!("{b}.attn_q")) {
                self.attention(&z, &b, tower, &pos, tower == Text && i % 4 == 0, state)?
            } else {
                self.convolution(&z, &b, tower, state)?
            };
            if tower == Text {
                y = self.norm(&y, &format!("{b}.post_attention_norm"))?
            }
            if tower == Wave {
                y = self.norm(&y, &format!("{b}.attn_post_norm"))?;
            }
            x = x.add(&y)?;
            let z = self.norm(&x, &format!("{b}.{ln2}"))?;
            let activated = if tower == Text && n == 1 {
                self.ffn.pair(
                    &z,
                    self.matrix(&format!("{b}.ffn_gate"))?,
                    self.matrix(&format!("{b}.ffn_up"))?,
                )?
            } else {
                let gate = self.linear(&z, &format!("{b}.ffn_gate"))?;
                let up = self.linear(&z, &format!("{b}.ffn_up"))?;
                if tower == Vision {
                    self.ffn.activate(gate, up)?
                } else {
                    gate.mul(&gate.sigmoid()?)?.mul(&up)?
                }
            };
            let mut ff = self.linear(&activated, &format!("{b}.ffn_down"))?;
            if tower == Text {
                ff = self.norm(&ff, &format!("{b}.post_ffw_norm"))?
            }
            if tower == Wave {
                ff = self.norm(&ff, &format!("{b}.ffn_post_norm"))?;
            }
            x = x.add(&ff)?;
            if n > 16 && i % 4 == 3 {
                x.eval()?;
                if !active() {
                    return Err(Error::Contract("cancelled"));
                }
            }
        }
        cache.offset += n;
        match tower {
            Text => self.norm(&x.slice_axis(0, n - 1, n)?, "output_norm"),
            Audio => self.norm(&x, "a.post_ln"),
            Vision => Ok(x),
            Depth | Wave => self.norm(&x, &format!("{prefix}output_norm")),
        }
    }
}

#[cfg(test)]
#[test]
#[ignore = "requires verified GGUF weights and Apple GPU"]
fn sliding_kv_preserves_logits() -> Result<()> {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut net = Network::new()?;
    net.load(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf"), false)?;
    let mut full = Cache::default();
    full.reserve(544, 5);
    net.run(net.embed(&[123; 544])?, Text, &mut full, &|| true)?
        .eval()?;
    let mut short = full.clone();
    short.compact_for_decode()?;
    assert_eq!(short.layers[4].kv.as_ref().unwrap().0.shape()[2], 260);
    assert_eq!(short.layers[2].kv.as_ref().unwrap().0.shape()[2], 549);
    for id in [124, 98, 76, 504, 77] {
        let x = net.embed(&[id])?;
        let baseline = net.run(x.clone(), Text, &mut full, &|| true)?.to_bytes()?;
        let actual = net.run(x, Text, &mut short, &|| true)?.to_bytes()?;
        assert!(actual == baseline, "logits differ at token {id}");
    }
    Ok(())
}

#[cfg(test)]
#[test]
#[ignore = "requires verified GGUF weights and Apple GPU"]
fn mobile_matvec_matches_apxinf() -> Result<()> {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut net = Network::new()?;
    net.load(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf"), false)?;
    for i in 0..24 {
        let w = |suffix: &str| net.matrix(&format!("blk.{i}.attn_{suffix}"));
        let Ok(q) = w("q") else { continue };
        let x = net.embed(&[i * 37 + 100])?;
        let weights = [q, w("k")?, w("v")?, w("gate")?];
        for (out, matrix) in net.projections.apply(&x, weights)?.iter().zip(weights) {
            assert!(
                out.to_bytes()? == net.decode.apply(matrix, &x)?.to_bytes()?,
                "layer {i}"
            );
        }
    }
    for name in [
        "blk.0.ffn_gate",
        "blk.0.ffn_down",
        "blk.2.attn_q",
        "token_embd",
    ] {
        let w = net.matrix(name)?;
        let input = A::from_f32(
            &net.stream,
            &[1, w.input],
            &(0..w.input)
                .map(|i| ((i * 19) % 53) as f32 / 26.0 - 1.0)
                .collect::<Vec<_>>(),
        )?
        .cast(BF16)?;
        let expected = net.quant.matmul(w, &input)?.to_bytes()?;
        let actual = net.linear(&input, name)?.to_bytes()?;
        assert!(actual == expected, "{name}");
    }
    Ok(())
}

#[test]
#[ignore = "requires Apple GPU and verified GGUF weights"]
fn paired_ffn_matches_apxinf() -> Result<()> {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut net = Network::new()?;
    net.load(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf"), false)?;
    for i in 0..24 {
        let x = net.embed(&[100 + i * 39])?;
        let gate = net.matrix(&format!("blk.{i}.ffn_gate"))?;
        let up = net.matrix(&format!("blk.{i}.ffn_up"))?;
        let a = net.quant.matmul(gate, &x)?;
        let b = net.quant.matmul(up, &x)?;
        let reference = a.mul(&a.sigmoid()?)?.mul(&b)?.to_bytes()?;
        for actual in [net.ffn.activate(a, b)?, net.ffn.pair(&x, gate, up)?] {
            let bytes = actual.to_bytes()?;
            let diff = bytes.iter().zip(&reference).filter(|(a, b)| a != b).count();
            assert_eq!(diff, 0, "layer {i}");
        }
    }
    Ok(())
}

#[cfg(test)]
#[test]
#[ignore = "requires verified GGUF weights and Apple GPU"]
fn compact_prefix_roundtrip() -> Result<()> {
    let dir = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
    let mut net = Network::new()?;
    net.load(&dir.join("LFM3-Omni-2B-Q4_K_M.gguf"), false)?;
    let mut original = Cache::default();
    let ids: Vec<u32> = (0..528).map(|i| i * 73 + 17).collect();
    net.run(net.embed(&ids)?, Text, &mut original, &|| true)?
        .eval()?;
    let small = original.prefix(255, true)?;
    assert!(small.packed.is_empty());
    let prefix = original.prefix(512, true)?;
    let mut reference = original.prefix(512, false)?.resume()?;
    let mut restored = prefix.resume()?;
    let bytes = |a: &A| a.numel() * a.dtype().size_in_bytes();
    let mut before = 0;
    let mut after = 0;
    let mut error = 0.;
    let mut energy = 0.;
    for (i, k, v) in &prefix.packed {
        assert!(prefix.base.layers[*i].kv.is_none());
        let (k1, v1) = reference.layers[*i].kv.as_ref().unwrap();
        let (k2, v2) = restored.layers[*i].kv.as_ref().unwrap();
        before += bytes(k1) + bytes(v1);
        after += k.iter().chain(v.iter()).map(bytes).sum::<usize>();
        for (a, b) in [(k1, k2), (v1, v2)] {
            assert_eq!(a.shape(), b.shape());
            for (u, w) in a.to_f32_vec()?.iter().zip(b.to_f32_vec()?) {
                error += (u - w).powi(2);
                energy += u * u;
            }
        }
    }
    let rms = (error / energy).sqrt();
    eprintln!("KV {before} -> {after} bytes, relative RMS {rms}");
    assert!(after > 0 && after * 32 == before * 17 && rms < 0.015);
    for c in [&mut reference, &mut restored] {
        c.reserve(16, 4);
    }
    let mut first = None;
    for c in [&mut reference, &mut restored, &mut prefix.resume()?] {
        let logits = net.run(net.embed(&ids[512..])?, Text, c, &|| true)?;
        let id = logits.argmax(-1)?.to_u32_scalar()?;
        assert_eq!(*first.get_or_insert(id), id);
    }
    Ok(())
}
