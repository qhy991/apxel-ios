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
            let side = if x.shape()[0] == 256 { 8 } else { 12 };
            // Merge each 2x2 raster cell in row-major order.
            x = x
                .reshape(&[side, 2, side, 2, 1024])?
                .transpose(&[0, 2, 1, 3, 4])?
                .reshape(&[side * side, 4096])?;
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
        let side = match rgba.len() {
            262144 => 256,
            589824 => 384,
            _ => return Err(Error::Contract("expected RGBA 256 or 384")),
        };
        // Upload 4 bytes per pixel. Keep expansion and normalization on Metal.
        let pixels = A::from_bytes(&self.stream, &[1, side, side, 4], U8, rgba)?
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
            .reshape(&[(side / 16) * (side / 16), 1024])?;
        let x = self.norm(&x, "v.embedding_norm")?;
        self.project(
            &self.run(x, Tower::Vision, &mut Cache::default(), active)?,
            true,
        )
    }
    fn mel_grid(&self, pcm: &[u8]) -> Result<A> {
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
        Ok(grid)
    }

    pub fn audio(
        &self,
        pcm: &[u8],
        active: &dyn Fn() -> bool,
        mut progress: AudioProgress,
    ) -> Result<A> {
        progress.advance(self, pcm, active, true)?;
        progress.encode(self, active, true)?;
        join(progress.encoded)
    }
    fn audio_block(&self, x: &A, cache: &mut Cache, active: &dyn Fn() -> bool) -> Result<A> {
        let x = self
            .linear(x, "a.pre_encode.out")?
            .add(self.tensor("a.pre_encode.out.bias")?)?;
        self.project(&self.run(x, Tower::Audio, cache, active)?, false)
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

// Each chunk handles 512 mel frames (5.12 s). The three stride-2
// convolutions see 15 frames. Keep 8 frames of real context on either
// side so streaming never pads a boundary that will later receive audio.
const CHUNK: usize = 512;
#[derive(Default)]
pub(super) struct AudioProgress {
    prefix: Vec<u8>,
    pieces: Vec<A>,
    cache: Cache,
    encoded: Vec<A>,
}
impl AudioProgress {
    pub fn advance(
        &mut self,
        net: &Network,
        pcm: &[u8],
        active: &dyn Fn() -> bool,
        finish: bool,
    ) -> Result<()> {
        if pcm.len() % 4 != 0
            || pcm.is_empty()
            || pcm.len() > 480800 * 4
            || !pcm
                .chunks_exact(4)
                .all(|v| f32::from_le_bytes(v.try_into().unwrap()).is_finite())
        {
            return Err(Error::Contract("invalid audio"));
        }
        if !pcm.starts_with(&self.prefix) {
            *self = Self::default();
        }
        let samples = pcm.len() / 4;
        let n = 1 + samples.saturating_sub(400).div_ceil(160);
        for start in ((self.pieces.len() + self.encoded.len()) * CHUNK..n).step_by(CHUNK) {
            if !active() {
                return Err(Error::Contract("cancelled"));
            }
            let full = (start + CHUNK + 8 - 1) * 160 + 400;
            if !finish && samples < full {
                break;
            }
            let stop = (start + CHUNK).min(n);
            let left = start.saturating_sub(8);
            let end = full.min(samples);
            let grid = net.mel_grid(&pcm[left * 160 * 4..end * 4])?;
            let from = (start - left) / 8;
            let piece =
                net.downsample(grid)?
                    .slice_axis(0, from, from + (stop - start).div_ceil(8))?;
            if !finish || n > CHUNK {
                piece.eval()?;
            }
            self.pieces.push(piece);
            if !finish {
                self.prefix
                    .extend_from_slice(&pcm[self.prefix.len()..end * 4]);
            }
        }
        Ok(())
    }
    pub fn stage(&mut self, net: &Network, pcm: &[u8], active: &dyn Fn() -> bool) -> Result<()> {
        self.advance(net, pcm, active, false)?;
        self.encode(net, active, false)
    }

    fn encode(&mut self, net: &Network, active: &dyn Fn() -> bool, finish: bool) -> Result<()> {
        if self.pieces.is_empty() {
            return Ok(());
        }
        if finish {
            let mut x = join(std::mem::take(&mut self.pieces))?;
            let count = x.shape()[0];
            // Keep the same BF16 matmul path as a full clip for a short
            // last chunk. Causal layers never attend to right padding.
            if !self.encoded.is_empty() && count <= 16 {
                x = x.pad(&[0, 0], &[64 - count, 0])?;
            }
            self.encoded.push(
                net.audio_block(&x, &mut self.cache, active)?
                    .slice_axis(0, 0, count)?,
            );
        } else {
            for part in self.pieces.drain(..) {
                let out = net.audio_block(&part, &mut self.cache, active)?;
                out.eval()?;
                self.encoded.push(out);
            }
        }
        Ok(())
    }
}
fn join(mut arrays: Vec<A>) -> Result<A> {
    match arrays.len() {
        0 => Err(Error::Contract("missing audio frames")),
        1 => Ok(arrays.pop().unwrap()),
        _ => A::concat(&arrays.iter().collect::<Vec<_>>(), 0),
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
            let pcm: Vec<u8> = (0..(n - 1) * 160 + 393)
                .flat_map(|i| (((i * 317) % 197) as f32 / 90. - 1.).to_le_bytes())
                .collect();
            let expected = net.downsample(net.mel_grid(&pcm)?)?.to_f32_vec()?;
            let mut progress = AudioProgress::default();
            for count in (64000..pcm.len()).step_by(64000) {
                progress.advance(&net, &pcm[..count], &|| true, false)?;
            }
            if n > 1024 {
                assert!(!progress.pieces.is_empty());
            }
            progress.advance(&net, &pcm, &|| true, true)?;
            let actual = join(progress.pieces)?.to_f32_vec()?;
            assert_eq!(actual.len(), expected.len());
            let max_diff = actual
                .iter()
                .zip(&expected)
                .map(|(a, b)| (a - b).abs())
                .fold(0_f32, f32::max);
            assert_eq!(max_diff, 0., "n={n}");
            if n > 1024 {
                let mut staged = AudioProgress::default();
                for stop in (352000..pcm.len()).step_by(327680) {
                    staged.stage(&net, &pcm[..stop], &|| true)?;
                }
                assert!(!staged.encoded.is_empty());
                let baseline = net
                    .audio(&pcm, &|| true, AudioProgress::default())?
                    .to_f32_vec()?;
                let actual = net.audio(&pcm, &|| true, staged)?.to_f32_vec()?;
                assert_eq!(actual.len(), baseline.len());
                let diff = actual
                    .iter()
                    .zip(&baseline)
                    .map(|(a, b)| (a - b).abs())
                    .fold(0f32, f32::max);
                eprintln!("encoded audio {n} max diff {diff}");
                let rel = actual
                    .iter()
                    .zip(&baseline)
                    .map(|(a, b)| (a - b) * (a - b))
                    .sum::<f32>()
                    / baseline.iter().map(|b| b * b).sum::<f32>();
                eprintln!("relative RMS {}", rel.sqrt());
                // Different Metal GEMM/attention tile sizes round differently in BF16.
                assert!(diff <= 0.04 && rel.sqrt() < 0.03);
            }
        }
        Ok(())
    }
}
