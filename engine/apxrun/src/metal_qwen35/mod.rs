//! ApxInf text factory for the 0.8B Qwen3.5 geometry. All activations and
//! recurrent state stay on the registered Metal stream; ApxInf owns sampling.
mod weights;
use apxinf_core::{Backend, Device, Error, Result, Tensor};
use apxinf_mlx::{fusions::GatedDeltaRecurrence, Array, MlxBackend, MlxDType};
use apxinf_model::{
    llm_trait::{LlmInput, LlmTrait},
    LoadOptions, LoadedModel,
};
use std::{cell::Cell, collections::HashMap, path::Path, sync::Arc};
use weights::*;

pub fn register() {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(|| apxinf_model::register("metal_qwen3_5", load));
}

fn load(
    path: &Path,
    device: Device,
    backend: Arc<dyn Backend>,
    _: &LoadOptions,
) -> Result<LoadedModel> {
    let backend = backend
        .as_any()
        .downcast_ref::<MlxBackend>()
        .ok_or(Error::UnsupportedDevice(device))?
        .clone();
    let weights = Weights::load(path, backend.stream())?;
    let recurrence = GatedDeltaRecurrence::new(backend.stream())?;
    Ok(LoadedModel::text(Box::new(Model {
        backend,
        weights,
        recurrence,
        state: Vec::new(),
        prefix: None,
        position: 0,
    })))
}

// Each layer retains either (convolution history, FP32 delta state) or (K,V).
type State = [Array; 2];

// ApxInf resets the sequence before calling prefill. Pass only a one-shot
// boundary through that synchronous call, never tokens or device buffers.
thread_local! {
    static PLAN_END: Cell<usize> = const { Cell::new(0) };
}

pub fn with_plan_prefix<T>(end: usize, run: impl FnOnce() -> T) -> T {
    struct Restore(usize);
    impl Drop for Restore {
        fn drop(&mut self) {
            PLAN_END.set(self.0);
        }
    }
    let _restore = Restore(PLAN_END.replace(end));
    run()
}

struct Prefix {
    ids: Vec<u32>,
    state: Vec<State>,
}

struct Model {
    backend: MlxBackend,
    weights: Weights,
    recurrence: GatedDeltaRecurrence,
    state: Vec<State>,
    prefix: Option<Prefix>,
    position: usize,
}
fn silu(x: &Array) -> Result<Array> {
    x.mul(&x.sigmoid()?)
}

fn attention(
    w: &Attention,
    x: &Array,
    offset: &Array,
    old: Option<&State>,
    n: usize,
) -> Result<(Array, State)> {
    let projected = w.q.apply(x)?.reshape(&[1, n, 8, 512])?;
    let q = projected
        .slice_axis(3, 0, 256)?
        .fast_rms_norm(&w.q_norm, 1e-6)?
        .transpose(&[0, 2, 1, 3])?
        .rope(offset, 64, false, 1e7, 1.)?;
    let gate = projected.slice_axis(3, 256, 512)?.reshape(&[1, n, 2048])?;
    let k =
        w.k.apply(x)?
            .reshape(&[1, n, 2, 256])?
            .fast_rms_norm(&w.k_norm, 1e-6)?
            .transpose(&[0, 2, 1, 3])?
            .rope(offset, 64, false, 1e7, 1.)?;
    let v =
        w.v.apply(x)?
            .reshape(&[1, n, 2, 256])?
            .transpose(&[0, 2, 1, 3])?;
    let (k, v) = match old {
        Some([keys, values]) => (
            Array::concat(&[keys, &k], 2)?,
            Array::concat(&[values, &v], 2)?,
        ),
        None => (k, v),
    };
    let y = q
        .sdpa(&k, &v, 1. / 16., n > 1, None)?
        .transpose(&[0, 2, 1, 3])?
        .reshape(&[1, n, 2048])?;
    Ok((w.out.apply(&y.mul(&gate.sigmoid()?)?)?, [k, v]))
}

impl Model {
    fn delta(&self, w: &Delta, x: &Array, old: Option<&State>, n: usize) -> Result<(Array, State)> {
        let stream = x.stream();
        let empty;
        let [history, state] = match old {
            Some(prev) => prev,
            None => {
                empty = [
                    Array::zeros(stream, &[1, 3, 6144], MlxDType::BF16)?,
                    Array::zeros(stream, &[1, 16, 128, 128], MlxDType::F32)?,
                ];
                &empty
            }
        };
        let combined = Array::concat(&[history, &w.qkv.apply(x)?], 1)?;
        let next = combined.slice_axis(1, n, n + 3)?.contiguous()?;
        let conv = silu(&combined.conv1d(&w.conv, 1, 0, 1, 6144)?)?;
        let head = |i: usize| {
            conv.slice_axis(2, i * 2048, (i + 1) * 2048)?
                .reshape(&[1, n, 16, 128])
        };
        let scale = |v| Array::scalar(stream, v, MlxDType::BF16);
        let q = head(0)?
            .fast_rms_norm_unweighted(1e-6 / 128.)?
            .mul(&scale(1. / 128.)?)?;
        let k = head(1)?
            .fast_rms_norm_unweighted(1e-6 / 128.)?
            .mul(&scale(1. / 128_f32.sqrt())?)?;
        let a = w.a.apply(x)?.add(&w.bias)?.logaddexp(&scale(0.)?)?;
        let g = w.decay.mul(&a)?.exp()?;
        let beta = w.b.apply(x)?.sigmoid()?;
        let (y, state) = self.recurrence.call(&q, &k, &head(2)?, &g, &beta, state)?;
        let norm = y
            .fast_rms_norm(&w.norm, 1e-6)?
            .reshape(&[1, n, 2048])?
            .cast(MlxDType::F32)?;
        let z = w.z.apply(x)?.cast(MlxDType::F32)?;
        let out = norm.mul(&silu(&z)?)?.cast(MlxDType::BF16)?;
        Ok((w.out.apply(&out)?, [next, state]))
    }
    fn step(&mut self, tokens: &[u32], start: usize, last: bool) -> Result<Tensor> {
        let n = tokens.len();
        if n == 0
            || start != self.position
            || n > 8192 - start
            || tokens.iter().any(|&t| t as usize >= VOCAB)
        {
            return Err(Error::Contract("invalid Qwen3.5 text sequence"));
        }
        let s = self.backend.stream();
        let ids = Array::from_i32(
            s,
            &[n],
            &tokens.iter().map(|&t| t as i32).collect::<Vec<_>>(),
        )?;
        let offset = Array::from_i32(s, &[1], &[start as i32])?;
        let mut x = self
            .weights
            .embedding
            .embed(&ids)?
            .reshape(&[1, n, WIDTH])?;
        let mut pending = Vec::with_capacity(LAYERS);
        for (i, w) in self.weights.layers.iter().enumerate() {
            let input = x.fast_rms_norm(&w.input, 1e-6)?;
            let old = self.state.get(i);
            let (update, next) = match &w.mixer {
                Mixer::Delta(d) => self.delta(d, &input, old, n)?,
                Mixer::Attention(a) => attention(a, &input, &offset, old, n)?,
            };
            pending.push(next);
            x = x.add(&update)?;
            let post = x.fast_rms_norm(&w.post, 1e-6)?;
            let activated = silu(&w.gate.apply(&post)?)?.mul(&w.up.apply(&post)?)?;
            x = x.add(&w.down.apply(&activated)?)?;
        }
        let x = if last { x.slice_axis(1, n - 1, n)? } else { x };
        let y = x
            .fast_rms_norm(&self.weights.norm, 1e-6)?
            .reshape(&[if last { 1 } else { n }, WIDTH])?;
        let logits = self.weights.embedding.apply(&y)?;
        let mut roots = vec![logits.clone()];
        roots.extend(pending.iter().flatten().cloned());
        s.eval(&roots)?;
        let output = self.backend.from_array(logits)?;
        self.state = pending;
        self.position += n;
        Ok(output)
    }
}
impl LlmTrait for Model {
    fn load(_: apxinf_loader::ModelConfig, _: HashMap<String, Tensor>, _: Device) -> Result<Self> {
        Err(Error::Contract("use the Qwen3.5 checkpoint factory"))
    }
    fn forward(&mut self, ids: &[u32], pos: u32) -> Result<Tensor> {
        self.step(ids, pos as usize, false)
    }
    fn prefill(&mut self, input: LlmInput<'_>) -> Result<Tensor> {
        if input.image.is_some() {
            return Err(Error::Contract("Qwen3.5 text only"));
        }
        let ids = input.token_ids;
        let end = PLAN_END.take();
        if !(64..=1024).contains(&end) || end >= ids.len() || ids.len() > 8192 {
            self.prefix = None;
            return self.step(ids, 0, true);
        }
        let (fixed, request) = ids.split_at(end);
        // Both attention KV and delta/convolution history are immutable MLX
        // arrays. Each step builds new arrays rather than mutating the snapshot.
        match &self.prefix {
            Some(saved) if saved.ids == fixed => {
                self.state.clone_from(&saved.state);
                self.position = end;
            }
            _ => {
                self.prefix = None;
                self.step(fixed, 0, true)?;
                self.prefix = Some(Prefix {
                    ids: fixed.to_vec(),
                    state: self.state.clone(),
                });
            }
        }
        self.step(request, end, true)
    }
    fn backend(&self) -> &dyn Backend {
        &self.backend
    }
    fn sequence_capacity(&self) -> Option<usize> {
        Some(8192)
    }
    fn vocab_size(&self) -> usize {
        VOCAB
    }
    fn reset(&mut self) {
        self.state.clear();
        self.position = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unused_or_consumed_boundaries_do_not_leak() {
        with_plan_prefix(256, || {
            with_plan_prefix(128, || assert_eq!(PLAN_END.take(), 128));
            assert_eq!(PLAN_END.take(), 256);
            assert_eq!(PLAN_END.take(), 0);
        });
        with_plan_prefix(512, || {});
        assert_eq!(PLAN_END.take(), 0);
    }

    #[test]
    #[ignore = "requires Apple GPU and BotPsy weights in APX_BOTPSY_DIR"]
    fn planner_snapshot_is_independent_of_user_and_decode() -> Result<()> {
        let path = std::env::var("APX_BOTPSY_DIR").unwrap();
        let backend = MlxBackend::new(0)?;
        let mut model = Model {
            weights: Weights::load(Path::new(&path), backend.stream())?,
            recurrence: GatedDeltaRecurrence::new(backend.stream())?,
            backend,
            position: 0,
            state: vec![],
            prefix: None,
        };
        let mut ids: Vec<u32> = (1..=87).collect();
        let run = |model: &mut Model, tokens: &[u32]| -> Result<Vec<u8>> {
            model.reset();
            let logits = with_plan_prefix(64, || model.prefill(LlmInput::text(tokens)))?;
            model.backend.array(&logits)?.to_bytes()
        };
        let a = run(&mut model, &ids)?;
        assert_eq!(model.prefix.as_ref().unwrap().ids, &ids[..64]);
        model.forward(&[99], ids.len() as u32)?;
        ids[80] += 1;
        let b = run(&mut model, &ids)?;
        assert_ne!(a, b);
        model.prefix = None;
        assert_eq!(b, run(&mut model, &ids)?);
        ids[80] -= 1;
        assert_eq!(a, run(&mut model, &ids)?);
        ids[25] += 1;
        let c = run(&mut model, &ids)?;
        assert_ne!(a, c);
        assert_eq!(model.prefix.as_ref().unwrap().ids, &ids[..64]);
        model.reset();
        model.prefill(LlmInput::text(&ids))?;
        assert!(model.prefix.is_none());
        Ok(())
    }
}
