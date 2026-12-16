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
    quant: KQuantKernels,
    matrices: HashMap<String, QMatrix>,
    dense: HashMap<String, A>,
    conv: CausalDepthwiseConv,
    text_rope: HalfSplitRope,
    audio_rope: HalfSplitRope,
    vision_rope: MropeHalfSplitRope,
}
#[derive(Default)]
struct State {
    history: Option<A>,
    kv: Option<(A, A)>,
}
#[derive(Default)]
pub(super) struct Cache {
    layers: [State; 24],
    offset: usize,
}

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Tower {
    Text,
    Vision,
    Audio,
}
use Tower::*;

struct Positions {
    ids: A,
    freq: A,
    local_freq: Option<A>,
    selector: Option<A>,
    mask: Option<A>,
}
impl Network {
    pub fn new() -> Result<Self> {
        let stream = Stream::metal(0)?;
        Ok(Self {
            quant: KQuantKernels::new(&stream)?,
            conv: CausalDepthwiseConv::new(&stream)?,
            text_rope: HalfSplitRope::new(&stream, 128)?,
            audio_rope: HalfSplitRope::new(&stream, 96)?,
            vision_rope: MropeHalfSplitRope::new(&stream, 64)?,
            stream,
            matrices: HashMap::new(),
            dense: HashMap::new(),
        })
    }

    pub fn load(&mut self, path: &Path, media: bool) -> Result<()> {
        let index = apxinf_loader::gguf::index(path).map_err(Error::Other)?;
        let (bytes, _) = A::map_file(&self.stream, path, 0, index.mmap.len() as u64)?;
        for t in &index.tensors {
            if t.name.starts_with("a.gen.") {
                continue;
            } // text output only
            let key = t
                .name
                .strip_suffix(".weight")
                .unwrap_or(&t.name)
                .to_string();
            if let Some(kind) = KQuant::from_ggml(t.ggml_type) {
                let [input, out] = *t.ne.as_slice() else {
                    return Err(Error::Contract("expected a matrix"));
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
        self.matrix(if media { "mm.0" } else { "token_embd" })?;
        Ok(())
    }
    fn matrix(&self, k: &str) -> Result<&QMatrix> {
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
            // Raster order. Each half of a rotary pair uses the same spatial axis.
            let mut ids = vec![0; 3 * n];
            for i in 0..n {
                ids[i] = (i / 24) as i32;
                ids[n + i] = (i % 24) as i32
            }
            let f = freq(16, 1e6, 16)?;
            return Ok(Positions {
                ids: A::from_i32(s, &[3, 1, n], &ids)?,
                freq: A::concat(&[&f, &f], 0)?,
                selector: Some(A::from_i32(s, &[32], &[[0; 16], [1; 16]].concat())?),
                local_freq: None,
                mask: None,
            });
        }
        let ids = A::from_i32(
            s,
            &[1, n],
            &(base as i32..(base + n) as i32).collect::<Vec<_>>(),
        )?;
        let window = if tower == Audio { 32 } else { 256 };
        let mask = if n > window {
            let values = (0..n * n)
                .map(|i| {
                    if i % n > i / n || i % n + window <= i / n {
                        -1e9
                    } else {
                        0.
                    }
                })
                .collect::<Vec<_>>();
            Some(A::from_f32(s, &[n, n], &values)?.cast(BF16)?)
        } else {
            None
        };
        let (freq, local_freq) = if tower == Audio {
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
        };
        let n = x.shape()[0];
        let projection = |suffix: &str, heads: usize| {
            self.linear(x, &format!("{b}.attn_{suffix}"))?
                .reshape(&[1, n, heads, d])?
                .transpose(&[0, 2, 1, 3])
        };
        let rotate = |suffix: &str, heads: usize| {
            let y = self.norm(
                &projection(suffix, heads)?,
                &format!("{b}.attn_{suffix}_norm"),
            )?;
            match tower {
                Text => self.text_rope.call(
                    &y,
                    &pos.ids,
                    if local {
                        pos.local_freq.as_ref().unwrap()
                    } else {
                        &pos.freq
                    },
                ),
                Audio => self.audio_rope.call(&y, &pos.ids, &pos.freq),
                Vision => {
                    self.vision_rope
                        .call(&y, &pos.ids, &pos.freq, pos.selector.as_ref().unwrap())
                }
            }
        };
        let q = rotate("q", h)?;
        let mut k = rotate("k", kv)?;
        let mut v = projection("v", kv)?;
        if let Some((pk, pv)) = state.kv.take() {
            k = A::concat(&[&pk, &k], 2)?;
            v = A::concat(&[&pv, &v], 2)?;
        }
        if tower == Text {
            // Keep only the previous 255 keys for the next 256-wide query.
            let end = k.shape()[2];
            let start = if local { end.saturating_sub(255) } else { 0 };
            state.kv = Some((k.slice_axis(2, start, end)?, v.slice_axis(2, start, end)?));
        }
        let mask = if local || tower == Audio {
            pos.mask.as_ref()
        } else {
            None
        };
        let mut y = q
            .sdpa(
                &k,
                &v,
                1. / (d as f32).sqrt(),
                tower != Vision && n > 1 && mask.is_none(),
                mask,
            )?
            .transpose(&[0, 2, 1, 3])?
            .reshape(&[n, h, d])?;
        if tower == Text {
            y = y.mul(
                &self
                    .linear(x, &format!("{b}.attn_gate"))?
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
            Audio => ("conv_pw1", "conv_dw", "conv_pw2"),
            Vision => ("conv2d_in_proj", "conv2d_spatial", "conv2d_out_proj"),
        };
        let (n, d) = (x.shape()[0], x.shape()[1]);
        let parts = self.linear(x, &format!("{b}.{input}"))?;
        let mut bx = parts
            .slice_axis(1, 0, d)?
            .mul(&parts.slice_axis(1, 2 * d, 3 * d)?)?;
        let w = self.tensor(&format!("{b}.{kernel}"))?;
        let y = if tower == Vision {
            bx.reshape(&[1, 24, 24, d])?
                .conv2d(&w.transpose(&[0, 2, 3, 1])?, [1; 2], [1; 2], [1; 2], d)?
                .reshape(&[n, d])?
        } else {
            if let Some(prev) = state.history.take() {
                bx = A::concat(&[&prev, &bx], 0)?
            }
            let len = bx.shape()[0];
            let taps = w.shape()[1];
            if tower == Text {
                state.history = Some(bx.slice_axis(0, len.saturating_sub(taps - 1), len)?)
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
        mut x: A,
        tower: Tower,
        cache: &mut Cache,
        active: &dyn Fn() -> bool,
    ) -> Result<A> {
        let (prefix, layers) = match tower {
            Text => ("", 24),
            Vision => ("v.", 14),
            Audio => ("a.", 17),
        };
        let n = x.shape()[0];
        let pos = self.positions(tower, n, cache.offset)?;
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
            x = x.add(&y)?;
            let z = self.norm(&x, &format!("{b}.{ln2}"))?;
            let gate = self.linear(&z, &format!("{b}.ffn_gate"))?;
            let up = self.linear(&z, &format!("{b}.ffn_up"))?;
            let mut ff = self.linear(
                &gate.mul(&gate.sigmoid()?)?.mul(&up)?,
                &format!("{b}.ffn_down"),
            )?;
            if tower == Text {
                ff = self.norm(&ff, &format!("{b}.post_ffw_norm"))?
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
            Text => self.linear(
                &self.norm(&x.slice_axis(0, n - 1, n)?, "output_norm")?,
                "token_embd",
            ),
            Audio => self.norm(&x, "a.post_ln"),
            Vision => Ok(x),
        }
    }
}
