use super::network::{Cache, Network, Tower};
use apxinf_core::{Error, Result};
use apxinf_mlx::{
    Array as A,
    MlxDType::{BF16, F32, U8},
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
        // Upload 4 bytes per pixel. Keep expansion and normalization on Metal.
        let pixels = A::from_bytes(&self.stream, &[1, 384, 384, 4], U8, rgba)?
            .slice_axis(3, 0, 3)?
            .cast(F32)?;
        let x = pixels
            .div(&scalar(&pixels, 127.5)?)?
            .sub(&scalar(&pixels, 1.)?)?
            .cast(BF16)?;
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
        if !pcm
            .chunks_exact(4)
            .all(|v| f32::from_le_bytes(v.try_into().unwrap()).is_finite())
        {
            return Err(Error::Contract("invalid audio"));
        }
        let count = pcm.len() / 4;
        let n = 1 + count.saturating_sub(400).div_ceil(160);
        let total = (n - 1) * 160 + 400;
        let samples = A::from_bytes(&self.stream, &[count], F32, pcm)?;
        let padded = if count == total {
            samples
        } else {
            samples.pad(&[0], &[total - count])?
        };
        // Overlapping windows reference a single PCM buffer, including the
        // right padding required by the last frame.
        let window: Vec<_> = (0..400)
            .map(|i| 0.5 - 0.5 * (std::f32::consts::TAU * i as f32 / 400.).cos())
            .collect();
        let frames = padded
            .as_strided(&[n, 400], &[160, 1], 0)?
            .mul(&A::from_f32(&self.stream, &[400], &window)?)?;
        let power = frames.rfft_power()?;
        let mel = power.matmul(&A::from_f32(&self.stream, &[201, 128], &mel_filters())?)?;
        let x = mel
            .log10()?
            .maximum(&scalar(&mel, -12.)?)?
            .add(&scalar(&mel, 4.)?)?
            .mul(&scalar(&mel, 0.25)?)?;
        let grid = x.transpose(&[1, 0])?.reshape(&[1, 128, n, 1])?;
        let x = self.downsample_chunks(&grid, active)?;
        let x = self
            .linear(&x, "a.pre_encode.out")?
            .add(self.tensor("a.pre_encode.out.bias")?)?;
        self.project(
            &self.run(x, Tower::Audio, &mut Cache::default(), active)?,
            false,
        )
    }
    fn downsample_chunks(&self, grid: &A, active: &dyn Fn() -> bool) -> Result<A> {
        let n = grid.shape()[2];
        // Three 3x3, stride-2 convolutions give a 15-frame receptive
        // field. Overlap chunks by a whole stride (8) to preserve alignment.
        // Only downsampling is chunked. Attention still sees the whole clip.
        const CHUNK: usize = 512;
        let mut pieces = Vec::new();
        for start in (0..n).step_by(CHUNK) {
            if !active() {
                return Err(Error::Contract("cancelled"));
            }
            let stop = (start + CHUNK).min(n);
            let left = start.saturating_sub(8);
            let right = (stop + 8).min(n);
            let part = self.downsample(grid.slice_axis(2, left, right)?)?;
            let from = (start - left) / 8;
            let piece = part.slice_axis(0, from, from + (stop - start).div_ceil(8))?;
            if n > CHUNK {
                piece.eval()?;
            }
            pieces.push(piece);
        }
        let x = if pieces.len() == 1 {
            pieces.pop().unwrap()
        } else {
            A::concat(&pieces.iter().collect::<Vec<_>>(), 0)?
        };
        Ok(x)
    }
    fn downsample(&self, mut x: A) -> Result<A> {
        let n = x.shape()[2];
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
        Ok(x)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires Apple GPU and APX_OMNI_DIR"]
    fn chunk_boundaries_match_whole_clip() -> Result<()> {
        let folder = std::path::PathBuf::from(std::env::var_os("APX_OMNI_DIR").unwrap());
        let mut net = Network::new()?;
        net.load(&folder.join("mmproj-LFM3-Omni-2B-Q4_K_M.gguf"), true)?;
        for n in [511, 512, 513, 1025, 2999] {
            let grid = A::from_f32(
                &net.stream,
                &[1, 128, n, 1],
                &(0..128 * n)
                    .map(|i| ((i * 317) % 197) as f32 / 90. - 1.)
                    .collect::<Vec<_>>(),
            )?;
            let expected = net.downsample(grid.clone())?.to_f32_vec()?;
            let actual = net.downsample_chunks(&grid, &|| true)?.to_f32_vec()?;
            assert_eq!(actual.len(), expected.len());
            let max_diff = actual
                .iter()
                .zip(&expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0_f32, f32::max);
            assert_eq!(max_diff, 0., "n={n}");
        }
        Ok(())
    }
}
