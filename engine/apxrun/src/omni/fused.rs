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

// Use one output row per SIMD group on iPhone. Reuse the pinned ApxInf shader and GGUF layout.
pub(super) struct Decode(MetalKernel, Array);
impl Decode {
    pub fn new(s: &Stream) -> Result<Self> {
        Ok(Self(
            MetalKernel::new(
                s,
                "apxinf_kquant_matvec",
                &["w", "x", "ids"],
                &["out"],
                include_str!("../../../apxinf/crates/apxinf-mlx/native/kquant_matvec.metal"),
                include_str!("../../../apxinf/crates/apxinf-mlx/native/kquant.h"),
            )?,
            Array::from_i32(s, &[1], &[0])?,
        ))
    }
    pub fn apply(&self, w: &apxinf_mlx::kquant::QMatrix, x: &Array) -> Result<Array> {
        use apxinf_mlx::{
            kquant::KQuant,
            MlxDType::U8,
            TemplateArg::{Bool, Int},
        };
        let sg = 4;
        if w.input == 0
            || w.input % 256 != 0
            || w.out == 0
            || w.input > 131072
            || w.out > 131072
            || w.bytes.shape() != [w.kind.row_bytes(w.input) * w.out]
            || w.bytes.dtype() != U8
            || x.shape() != [1, w.input]
            || x.dtype() != BF16
        {
            return Err(Error::Contract("invalid decode matrix"));
        }
        let kind = match w.kind {
            KQuant::Q3K => 11,
            KQuant::Q4K => 12,
            KQuant::Q6K => 14,
        };
        // SAFETY: one full activation, exactly out contiguous block rows. R is 1,
        // the shader guards excess SIMD groups and GATHER is disabled.
        let y = unsafe {
            self.0.call(
                &[w.bytes.clone(), x.clone(), self.1.clone()],
                &[(&[1, w.out], BF16)],
                [w.out.div_ceil(sg) * 32 * sg, 1, 1],
                [32 * sg, 1, 1],
                &[
                    ("KIND", Int(kind)),
                    ("NB", Int((w.input / 256) as i32)),
                    ("OUT", Int(w.out as i32)),
                    ("STRIDE", Int(0)),
                    ("OFFSET", Int(0)),
                    ("EXPERTS", Int(1)),
                    ("R", Int(1)),
                    ("SG", Int(sg as i32)),
                    ("MT", Int(1)),
                    ("GATHER", Bool(false)),
                    ("TOPK", Int(1)),
                    ("BCAST", Bool(false)),
                ],
            )?
        };
        Ok(y.into_iter().next().unwrap())
    }
}

// One activation tile feeds two independent Q4_K rows. Keep the same
// reduction order and BF16 boundaries as two ApxInf projections.
const PAIR: &str = r#"
uint row = thread_position_in_grid.x / 32;
uint lane = thread_index_in_simdgroup;
float g[1] = {0.f}, u[1] = {0.f};
for (uint block = lane / 16; block < 8; block += 2) {
    uint j = lane % 16;
    float tile[1][16], sums[1] = {0.f};
    for (uint t = 0; t < 16; t += 4) {
        uint i = block * 256 + j * 16 + t;
        float4 a = float4(x[i],x[i+1],x[i+2],x[i+3]);
        sums[0] += (a.x+a.y)+(a.z+a.w);
        for (uint p=0; p<4; ++p) tile[0][t+p]=a[p];
    }
    uint offset = (row * 8 + block) * 144;
    kq_dot<KQ_Q4K,1>(gate+offset,j,tile,sums,g);
    kq_dot<KQ_Q4K,1>(up+offset,j,tile,sums,u);
}
T a=T(simd_sum(g[0])), b=T(simd_sum(u[0]));
if (lane==0) out[row]=apxel_swiglu(a,b);
"#;
const ACTIVATION: &str = r#"
template<typename S> inline S apxel_swiglu(S a,S b) {
    auto tail=1/(1+metal::precise::exp(metal::abs(a)));
    S sigmoid=S(a<0 ? tail : 1-tail);
    return S(S(a*sigmoid)*b);
}
"#;
pub(super) struct FeedForward {
    pair: MetalKernel,
    activation: MetalKernel,
}
impl FeedForward {
    pub fn new(stream: &Stream) -> Result<Self> {
        let header = format!(
            "{}\n{}",
            include_str!("../../../apxinf/crates/apxinf-mlx/native/kquant.h"),
            ACTIVATION
        );
        Ok(Self {
            pair: MetalKernel::new(
                stream,
                "apxel_omni_gate_up",
                &["x", "gate", "up"],
                &["out"],
                PAIR,
                &header,
            )?,
            activation: MetalKernel::new(
                stream,
                "apxel_omni_activation",
                &["gate", "up"],
                &["out"],
                "uint i=thread_position_in_grid.x; out[i]=apxel_swiglu(gate[i],up[i]);",
                ACTIVATION,
            )?,
        })
    }
    pub fn pair(
        &self,
        x: &Array,
        gate: &apxinf_mlx::kquant::QMatrix,
        up: &apxinf_mlx::kquant::QMatrix,
    ) -> Result<Array> {
        use apxinf_mlx::{kquant::KQuant, MlxDType::U8};
        if x.shape() != [1, 2048]
            || x.dtype() != BF16
            || [gate, up].iter().any(|w| {
                w.input != 2048
                    || w.out != 7680
                    || w.kind != KQuant::Q4K
                    || w.bytes.dtype() != U8
                    || w.bytes.shape() != [7680 * 8 * 144]
            })
        {
            return Err(Error::Contract("invalid paired FFN shape"));
        }
        // SAFETY: 7680 full SIMD groups, each reading exactly eight Q4_K
        // blocks from each validated row. Only lane zero writes its result.
        let y = unsafe {
            self.pair.call(
                &[x.clone(), gate.bytes.clone(), up.bytes.clone()],
                &[(&[1, 7680], BF16)],
                [7680 * 32, 1, 1],
                [128, 1, 1],
                &[("T", TemplateArg::DType(BF16))],
            )?
        };
        Ok(y.into_iter().next().unwrap())
    }
    pub fn activate(&self, gate: Array, up: Array) -> Result<Array> {
        if gate.dtype() != BF16
            || up.dtype() != BF16
            || gate.shape() != up.shape()
            || gate.numel() == 0
            || gate.numel() > i32::MAX as usize
            || gate.numel() % 256 != 0
        {
            return Err(Error::Contract("invalid SwiGLU shape"));
        }
        let shape = gate.shape().to_vec();
        let count = gate.numel();
        // SAFETY: exactly one lane per element in both equal-size arrays.
        let y = unsafe {
            self.activation.call(
                &[gate, up],
                &[(&shape, BF16)],
                [count, 1, 1],
                [256, 1, 1],
                &[],
            )?
        };
        Ok(y.into_iter().next().unwrap())
    }
}

// One dispatch for Q, K, V and the per-head gate. Use MetalInfer's shared
// input GEMV scheduling with ApxInf K-block dots, including the Q6_K V rows.
const QKVG: &str = r#"
uint row = thread_position_in_grid.x / 32;
uint lane = thread_index_in_simdgroup;
float acc[1] = {0.f};
for (uint block = lane / 16; block < 8; block += 2) {
    uint j = lane % 16;
    float tile[1][16], sums[1] = {0.f};
    for (uint t = 0; t < 16; t += 4) {
        uint i = block*256 + j*16 + t;
        float4 a = float4(x[i],x[i+1],x[i+2],x[i+3]);
        sums[0] += (a.x+a.y)+(a.z+a.w);
        for (uint p=0; p<4; ++p) tile[0][t+p]=a[p];
    }
    if (row < 2048) kq_dot<KQ_Q4K,1>(qw+(row*8+block)*144,j,tile,sums,acc);
    else if (row < 2560) kq_dot<KQ_Q4K,1>(kw+((row-2048)*8+block)*144,j,tile,sums,acc);
    else if (row < 3072) kq_dot<VK,1>(vw+((row-2560)*8+block)*kq_block_bytes<VK>(),j,tile,sums,acc);
    else kq_dot<KQ_Q4K,1>(gw+((row-3072)*8+block)*144,j,tile,sums,acc);
}
T y=T(simd_sum(acc[0]));
if (lane==0) {
    if (row<2048) q[row]=y;
    else if (row<2560) k[row-2048]=y;
    else if (row<3072) v[row-2560]=y;
    else gate[row-3072]=y;
}
"#;

pub(super) struct Projections(MetalKernel);
impl Projections {
    pub fn new(s: &Stream) -> Result<Self> {
        Ok(Self(MetalKernel::new(
            s,
            "apxel_omni_attention_projection",
            &["x", "qw", "kw", "vw", "gw"],
            &["q", "k", "v", "gate"],
            QKVG,
            include_str!("../../../apxinf/crates/apxinf-mlx/native/kquant.h"),
        )?))
    }
    pub fn apply(
        &self,
        x: &Array,
        weights: [&apxinf_mlx::kquant::QMatrix; 4],
    ) -> Result<[Array; 4]> {
        use apxinf_mlx::{kquant::KQuant, MlxDType::U8};
        let vk = match weights[2].kind {
            KQuant::Q4K => 12,
            KQuant::Q6K => 14,
            _ => return Err(Error::Contract("unsupported V layout")),
        };
        let dims = [2048, 512, 512, 16];
        if x.shape() != [1, 2048]
            || x.dtype() != BF16
            || weights.iter().enumerate().any(|(i, w)| {
                w.out != dims[i]
                    || w.input != 2048
                    || (i != 2 && w.kind != KQuant::Q4K)
                    || w.bytes.dtype() != U8
                    || w.bytes.shape() != [w.out * w.kind.row_bytes(w.input)]
            })
        {
            return Err(Error::Contract("invalid attention projections"));
        }
        let [q, k, v, g] = weights;
        // SAFETY: 3088 SIMD groups exactly cover the four disjoint row
        // ranges above. Each group reads eight validated blocks and one input.
        let outputs = unsafe {
            self.0.call(
                &[
                    x.clone(),
                    q.bytes.clone(),
                    k.bytes.clone(),
                    v.bytes.clone(),
                    g.bytes.clone(),
                ],
                &[
                    (&[1, 2048], BF16),
                    (&[1, 512], BF16),
                    (&[1, 512], BF16),
                    (&[1, 16], BF16),
                ],
                [3088 * 32, 1, 1],
                [128, 1, 1],
                &[
                    ("T", TemplateArg::DType(BF16)),
                    ("VK", TemplateArg::Int(vk)),
                ],
            )?
        };
        outputs
            .try_into()
            .map_err(|_| Error::Contract("missing attention projection"))
    }
}
