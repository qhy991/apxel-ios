//! Text-tower specializations using ApxInf's MLX Metal kernel bridge.
use apxinf_core::{Error, Result};
use apxinf_mlx::{
    Array, MetalKernel,
    MlxDType::{BF16, F32, I32},
    Stream, TemplateArg,
};

// Same fused operation as MetalInfer qk_norm_rope, specialized for LFM3's
// 16+4 heads and epsilon. A SIMD group owns a head, including both halves.
// Preserve the MLX BF16 rounding points before the FP32 rotary transform.
const QK: &str = r#"
uint group = thread_position_in_grid.x / 32;
uint lane = thread_index_in_simdgroup;
uint t = group / 20;
uint h = group % 20;
bool query = h < 16;
uint heads = query ? 16 : 4;
uint head = query ? h : h - 16;
uint row = (t * heads + head) * 128;
uint dst = (head * positions_shape[1] + t) * 128;
float x[4];
float ss = 0.0f;
#pragma unroll
for (uint j = 0; j < 4; ++j) {
    uint c = lane * 4 + j;
    x[j] = float(query ? q[row+c] : k[row+c]);
    ss += x[j] * x[j];
}
float scale = metal::precise::rsqrt(simd_sum(ss) / 128.f + 1e-5f);
#pragma unroll
for (uint j = 0; j < 4; ++j) {
    uint c = lane * 4 + j;
    T w = query ? qw[c] : kw[c];
    float a = float(T(T(x[j] * scale) * w));
    float b = simd_shuffle_xor(a, ushort(16));
    float theta = float(positions[t]) * freq[c % 64];
    float cs = metal::cos(theta);
    float sn = metal::sin(theta);
    T y = T(c < 64 ? a * cs - b * sn : a * cs + b * sn);
    if (query) qout[dst+c] = y;
    else kout[dst+c] = y;
}
"#;

pub(super) struct QkRope(MetalKernel);
impl QkRope {
    pub fn new(s: &Stream) -> Result<Self> {
        Ok(Self(MetalKernel::new(
            s,
            "apxel_omni_qk_rope",
            &["q", "k", "qw", "kw", "positions", "freq"],
            &["qout", "kout"],
            QK,
            "",
        )?))
    }
    pub fn apply(
        &self,
        q: &Array,
        k: &Array,
        qw: &Array,
        kw: &Array,
        positions: &Array,
        freq: &Array,
    ) -> Result<(Array, Array)> {
        let n = positions.numel();
        if !(1..=2048).contains(&n)
            || positions.shape() != [1, n]
            || positions.dtype() != I32
            || freq.shape() != [64]
            || freq.dtype() != F32
            || q.shape() != [n, 2048]
            || k.shape() != [n, 512]
            || qw.shape() != [128]
            || kw.shape() != [128]
            || [q, k, qw, kw].iter().any(|x| x.dtype() != BF16)
        {
            return Err(Error::Contract("invalid Omni QK rotation inputs"));
        }
        // SAFETY: 20 SIMD groups per position, 32 lanes per group. Each lane
        // reads and writes four distinct channels of one 128-wide head. MLX
        // supplies row-contiguous buffers. All position and frequency reads
        // are bounded by the shapes above. Apple GPUs have 32-lane SIMD groups.
        let mut outputs = unsafe {
            self.0.call(
                &[
                    q.clone(),
                    k.clone(),
                    qw.clone(),
                    kw.clone(),
                    positions.clone(),
                    freq.clone(),
                ],
                &[(&[1, 16, n, 128], BF16), (&[1, 4, n, 128], BF16)],
                [n * 20 * 32, 1, 1],
                [128, 1, 1],
                &[("T", TemplateArg::DType(BF16))],
            )?
        };
        let k = outputs.pop().unwrap();
        Ok((outputs.pop().unwrap(), k))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use apxinf_mlx::fusions::HalfSplitRope;
    #[test]
    fn fused_qk_matches_apxinf() -> Result<()> {
        let s = Stream::metal(0)?;
        let fused = QkRope::new(&s)?;
        let rope = HalfSplitRope::new(&s, 128)?;
        let input = |shape: &[usize], seed: usize| {
            Array::from_f32(
                &s,
                shape,
                &(0..shape.iter().product())
                    .map(|i| ((i * 751 + seed) % 997) as f32 / 165. - 3.)
                    .collect::<Vec<_>>(),
            )?
            .cast(BF16)
        };
        let qw = input(&[128], 3)?;
        let kw = input(&[128], 37)?;
        for n in [1, 19, 257, 513] {
            let q = input(&[n, 2048], 1)?;
            let k = input(&[n, 512], 47)?;
            let p = Array::from_i32(&s, &[1, n], &(174..174 + n as i32).collect::<Vec<_>>())?;
            for local in [false, true] {
                let theta = if local { 1e4_f32 } else { 1e6_f32 };
                let freq = Array::from_f32(
                    &s,
                    &[64],
                    &(0..64)
                        .map(|i| {
                            if !local && i >= 32 {
                                0.
                            } else {
                                theta.powf(-(i as f32) / 64.)
                            }
                        })
                        .collect::<Vec<_>>(),
                )?;
                let (qout, kout) = fused.apply(&q, &k, &qw, &kw, &p, &freq)?;
                for (x, w, out, h) in [(&q, &qw, qout, 16), (&k, &kw, kout, 4)] {
                    let norm = x
                        .reshape(&[1, n, h, 128])?
                        .transpose(&[0, 2, 1, 3])?
                        .fast_rms_norm(w, 1e-5)?;
                    let reference = rope.call(&norm, &p, &freq)?.to_bytes()?;
                    let actual = out.to_bytes()?;
                    let diff = actual
                        .iter()
                        .zip(&reference)
                        .filter(|(a, b)| **a != **b)
                        .count();
                    assert_eq!(diff, 0, "n={n} h={h} local={local}");
                }
            }
        }
        Ok(())
    }
}
