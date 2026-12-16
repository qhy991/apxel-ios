use super::network::{Cache, Network, Tower};
use apxinf_core::{Error, Result};
use apxinf_mlx::{
    Array as A,
    MlxDType::{BF16, F32},
};

fn scalar(x: &A, value: f32) -> Result<A> {
    A::scalar(x.stream(), value, x.dtype())
}

/// Periodic Hann, 25 ms windows, 10 ms stride. Slaney area-normalized filters.
fn mel_filters() -> Vec<f32> {
    let hz = |mel: f32| {
        if mel < 15. {
            mel * 200. / 3.
        } else {
            1000. * 6.4_f32.powf((mel - 15.) / 27.)
        }
    };
    let max = 15. + 27. * 8_f32.ln() / 6.4_f32.ln();
    let edge = |i: usize| hz(i as f32 * max / 129.);
    let mut filters = vec![0.; 201 * 128];
    for m in 0..128 {
        let (lo, mid, hi) = (edge(m), edge(m + 1), edge(m + 2));
        for j in 0..201 {
            let f = j as f32 * 40.;
            filters[j * 128 + m] =
                ((f - lo) / (mid - lo)).min((hi - f) / (hi - mid)).max(0.) * 2. / (hi - lo);
        }
    }
    filters
}
impl Network {
    fn project(&self, x: &A, vision: bool) -> Result<A> {
        let (ln, fc1, fc2, eps) = if vision {
            ("mm.input_norm", "mm.0", "mm.2", 1e-6)
        } else {
            ("mm.a.mlp.0", "mm.a.mlp.1", "mm.a.mlp.3", 1e-5)
        };
        let bias = |k: &str| self.tensor(&format!("{k}.bias"));
        let mut x = x.fast_layer_norm(Some(self.tensor(ln)?), Some(bias(ln)?), eps)?;
        if vision {
            // Merge each 2x2 raster cell in row-major order.
            x = x
                .reshape(&[12, 2, 12, 2, 1024])?
                .transpose(&[0, 2, 1, 3, 4])?
                .reshape(&[144, 4096])?;
        }
        let x = self.linear(&x, fc1)?.add(bias(fc1)?)?;
        let gelu = x.mul(&scalar(&x, 0.5)?)?.mul(
            &x.mul(&scalar(&x, std::f32::consts::FRAC_1_SQRT_2)?)?
                .erf()?
                .add(&scalar(&x, 1.)?)?,
        )?;
        self.linear(&gelu, fc2)?.add(bias(fc2)?)
    }
    pub fn image(&self, rgba: &[u8], active: &dyn Fn() -> bool) -> Result<A> {
        if rgba.len() != 384 * 384 * 4 {
            return Err(Error::Contract("expected RGBA 384"));
        }
        let pixels: Vec<_> = rgba
            .chunks_exact(4)
            .flat_map(|p| p[..3].iter().map(|&v| v as f32 / 127.5 - 1.))
            .collect();
        let x = A::from_f32(&self.stream, &[1, 384, 384, 3], &pixels)?.cast(BF16)?;
        let w = self
            .tensor("v.patch_embd")?
            .add(self.tensor("v.patch_embd.weight.1")?)?
            .transpose(&[0, 2, 3, 1])?;
        let x = x
            .conv2d(&w, [16; 2], [0; 2], [1; 2], 1)?
            .reshape(&[576, 1024])?;
        let x = self.norm(&x, "v.embedding_norm")?;
        self.project(
            &self.run(x, Tower::Vision, &mut Cache::default(), active)?,
            true,
        )
    }
    pub fn audio(&self, pcm: &[u8], active: &dyn Fn() -> bool) -> Result<A> {
        if pcm.len() % 4 != 0 || pcm.is_empty() || pcm.len() > 480800 * 4 {
            return Err(Error::Contract("invalid audio size"));
        }
        let mut samples: Vec<_> = pcm
            .chunks_exact(4)
            .map(|s| f32::from_le_bytes(s.try_into().unwrap()))
            .collect();
        if !samples.iter().all(|v| v.is_finite()) {
            return Err(Error::Contract("invalid audio"));
        }
        let n = 1 + samples.len().saturating_sub(400).div_ceil(160);
        samples.resize((n - 1) * 160 + 400, 0.);
        let window: Vec<_> = (0..400)
            .map(|i| 0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / 400.).cos())
            .collect();
        let mut frames = Vec::with_capacity(n * 400);
        for chunk in samples.windows(400).step_by(160) {
            frames.extend(chunk.iter().zip(&window).map(|(x, w)| x * w))
        }
        let power = A::from_f32(&self.stream, &[n, 400], &frames)?.rfft_power()?;
        let mel = power.matmul(&A::from_f32(&self.stream, &[201, 128], &mel_filters())?)?;
        let x = mel
            .log10()?
            .maximum(&scalar(&mel, -12.)?)?
            .add(&scalar(&mel, 4.)?)?
            .mul(&scalar(&mel, 0.25)?)?;
        let mut x = x.transpose(&[1, 0])?.reshape(&[1, 128, n, 1])?;
        for (i, stride, groups) in [(0, 2, 1), (2, 2, 256), (3, 1, 1), (5, 2, 256), (6, 1, 1)] {
            let k = format!("a.conv1d.{i}");
            let w = self.tensor(&k)?.transpose(&[0, 2, 3, 1])?.cast(F32)?;
            x = x
                .conv2d(&w, [stride; 2], [stride - 1; 2], [1; 2], groups)?
                .add(&self.tensor(&format!("{k}.bias"))?.reshape(&[256])?)?;
            if matches!(i, 0 | 3 | 6) {
                x = x.mul(&x.sigmoid()?)?
            }
        }
        let x = x
            .transpose(&[0, 2, 3, 1])?
            .reshape(&[n.div_ceil(8), 4096])?
            .cast(BF16)?;
        let x = self
            .linear(&x, "a.pre_encode.out")?
            .add(self.tensor("a.pre_encode.out.bias")?)?;
        self.project(
            &self.run(x, Tower::Audio, &mut Cache::default(), active)?,
            false,
        )
    }
}
