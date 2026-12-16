//! Device micro-benchmarks on the real GGUF weights, to tell what bounds a
//! decode step: memory bandwidth for weight reads, or per-dispatch GPU cost.
//!
//! Each measurement maps the tensor's bytes zero-copy from the file, so the
//! pages are file-backed exactly as they are during generation, runs the call
//! `repeats` times after `warmup` untimed calls, and reports the median.
use std::path::Path;
use std::time::Instant;

use apxinf_mlx::kquant::{KQuant, KQuantKernels, QExperts, QMatrix};
use apxinf_mlx::{Array, MlxDType, Stream};

fn median(mut v: Vec<f64>) -> f64 {
    v.sort_by(f64::total_cmp);
    v[v.len() / 2]
}

/// `f(i)` runs once per iteration and returns the array to evaluate.
fn time(stream: &Stream, warmup: usize, repeats: usize, mut f: impl FnMut(usize) -> Array) -> Result<f64, String> {
    let mut each = || -> Result<(), String> {
        let out = f(0);
        stream.eval(&[out]).map_err(|e| e.to_string())
    };
    for _ in 0..warmup {
        each()?;
    }
    let mut samples = Vec::with_capacity(repeats);
    for i in 0..repeats {
        let start = Instant::now();
        let out = f(i);
        stream.eval(&[out]).map_err(|e| e.to_string())?;
        samples.push(start.elapsed().as_secs_f64());
    }
    Ok(median(samples))
}

pub fn run(model: &Path, out: &mut impl std::io::Write) -> Result<(), String> {
    let stream = Stream::metal(0).map_err(|e| e.to_string())?;
    let kernels = KQuantKernels::new(&stream).map_err(|e| e.to_string())?;
    let index = apxinf_loader::gguf::index(model)?;
    let mut line = |s: String| {
        let _ = writeln!(out, "{s}");
        let _ = out.flush();
    };
    if let Some(caps) = stream.metal_caps() {
        line(format!("device         {caps:?}"));
    }

    let mapped = |name: &str, len: usize| -> Result<Array, String> {
        let info = index.tensor(name).ok_or_else(|| format!("no tensor {name}"))?;
        Array::map_file(&stream, model, info.start as u64, len as u64)
            .map(|(array, _)| array)
            .map_err(|e| e.to_string())
    };
    let x2048 = Array::zeros(&stream, &[1, 1, 2048], MlxDType::BF16).map_err(|e| e.to_string())?;
    x2048.eval().map_err(|e| e.to_string())?;
    let x512 = Array::zeros(&stream, &[1, 1, 512], MlxDType::BF16).map_err(|e| e.to_string())?;
    x512.eval().map_err(|e| e.to_string())?;

    // 1. Pure read bandwidth: one sum over a 256 MiB BF16 buffer.
    let big_len = 128usize << 20;
    let big = Array::zeros(&stream, &[big_len], MlxDType::BF16).map_err(|e| e.to_string())?;
    big.eval().map_err(|e| e.to_string())?;
    let s = time(&stream, 3, 15, |_| big.sum(&[0], false).map_err(|e| e.to_string()).unwrap())?;
    line(format!(
        "bandwidth      sum of 256 MiB BF16: {:.1} us, {:.0} GB/s",
        s * 1e6,
        (big_len * 2) as f64 / s / 1e9
    ));

    // 2. Output head Q6_K [130560, 2048].
    let head_len = 130_560 * KQuant::Q6K.row_bytes(2048);
    let head = QMatrix {
        bytes: mapped("output.weight", head_len)?,
        kind: KQuant::Q6K,
        out: 130_560,
        input: 2048,
    };
    let s = time(&stream, 5, 40, |_| kernels.matmul(&head, &x2048).map_err(|e| e.to_string()).unwrap())?;
    line(format!(
        "head           Q6_K [130560,2048] matvec: {:.1} us, {:.0} GB/s, {:.1} ms per 28 layers' worth of attention",
        s * 1e6,
        head_len as f64 / s / 1e9,
        s * 1e3
    ));

    // Every batched measurement sums its outputs, so each call is part of the
    // evaluated graph. A loop whose result is only the last call lets MLX drop
    // the earlier ones as dead code, which reads as an impossible bandwidth.
    fn chain(n: usize, mut f: impl FnMut() -> Array) -> Array {
        let mut acc: Option<Array> = None;
        for _ in 0..n {
            let out = f();
            acc = Some(match acc {
                None => out,
                Some(a) => a.add(&out).expect("add"),
            });
        }
        acc.expect("n > 0")
    }

    // 3. Dispatch slope: N tiny matvecs in one evaluation, so the per-call
    //    cost is the slope and the intercept is what one evaluation costs.
    let tiny_len = 256 * KQuant::Q4K.row_bytes(2048);
    let tiny = QMatrix {
        bytes: mapped("blk.1.attn_k.weight", tiny_len)?,
        kind: KQuant::Q4K,
        out: 256,
        input: 2048,
    };
    for n in [1usize, 8, 32, 128] {
        let s = time(&stream, 3, 25, |_| {
            chain(n, || kernels.matmul(&tiny, &x2048).expect("matmul"))
        })?;
        line(format!(
            "dispatch       {n:>3} x Q4_K [256,2048] matvec in one eval: {:.1} us total, {:.2} us each",
            s * 1e6,
            s * 1e6 / n as f64
        ));
    }
    let one = Array::zeros(&stream, &[1, 2048], MlxDType::BF16).map_err(|e| e.to_string())?;
    one.eval().map_err(|e| e.to_string())?;
    for n in [1usize, 128] {
        let s = time(&stream, 3, 25, |_| chain(n, || one.add(&one).expect("add")))?;
        line(format!(
            "dispatch       {n:>3} x elementwise add [1,2048] in one eval: {:.1} us total, {:.2} us each",
            s * 1e6,
            s * 1e6 / n as f64
        ));
    }

    // 4. Attention projection Q4_K [4096, 2048], one call and 28 chained.
    let q_len = 4096 * KQuant::Q4K.row_bytes(2048);
    let query = QMatrix {
        bytes: mapped("blk.1.attn_q.weight", q_len)?,
        kind: KQuant::Q4K,
        out: 4096,
        input: 2048,
    };
    let s1 = time(&stream, 5, 60, |_| kernels.matmul(&query, &x2048).map_err(|e| e.to_string()).unwrap())?;
    line(format!(
        "attn_q         Q4_K [4096,2048] matvec x1: {:.1} us, {:.0} GB/s",
        s1 * 1e6,
        q_len as f64 / s1 / 1e9
    ));
    let s28 = time(&stream, 3, 25, |_| {
        chain(28, || kernels.matmul(&query, &x2048).expect("matmul"))
    })?;
    line(format!(
        "attn_q         x28 chained: {:.1} us total, {:.1} us each, {:.0} GB/s",
        s28 * 1e6,
        s28 * 1e6 / 28.0,
        28.0 * q_len as f64 / s28 / 1e9
    ));

    // 5. Routed experts, layer 1: fixed cost against per-slot cost.
    let info = index.tensor("blk.1.moe_exps_packed.weight").ok_or("no packed experts")?;
    let stride = info.ne[0];
    let blob = mapped("blk.1.moe_exps_packed.weight", 160 * stride)?;
    let family = |offset: usize, out: usize, input: usize| QExperts {
        blob: blob.clone(),
        kind: KQuant::Q3K,
        experts: 160,
        expert_stride: stride,
        offset,
        out,
        input,
    };
    let gate_len = 512 * KQuant::Q3K.row_bytes(2048);
    let down_len = 2048 * KQuant::Q3K.row_bytes(512);
    let gate = family(0, 512, 2048);
    for k in [1usize, 4, 8, 16] {
        let ids: Vec<i32> = (0..k as i32).map(|i| (i * 7 + 3) % 160).collect();
        let ids = Array::from_i32(&stream, &[1, k], &ids).map_err(|e| e.to_string())?;
        let s = time(&stream, 5, 60, |_| kernels.gather_matmul(&gate, &x2048, &ids).map_err(|e| e.to_string()).unwrap())?;
        line(format!(
            "experts gate   Q3_K {k:>2}-of-160 gather: {:.1} us, {:.0} GB/s",
            s * 1e6,
            k as f64 * gate_len as f64 / s / 1e9
        ));
    }

    // 6. A step's worth of routed experts: 27 layers, 16 slots each, every
    //    layer a different expert set, gate + up + down, all chained.
    // One blob per layer, addressed three ways: gate and up are [512, 2048]
    // matrices, down is [2048, 512], all 450,560 bytes of Q3_K.
    let layers: Vec<(QExperts, QExperts, QExperts)> = (1..28)
        .map(|layer| {
            let name = format!("blk.{layer}.moe_exps_packed.weight");
            let blob = mapped(&name, 160 * stride).expect("map");
            let family = |offset: usize, out: usize, input: usize| QExperts {
                blob: blob.clone(),
                kind: KQuant::Q3K,
                experts: 160,
                expert_stride: stride,
                offset,
                out,
                input,
            };
            (family(0, 512, 2048), family(gate_len, 512, 2048), family(2 * gate_len, 2048, 512))
        })
        .collect();
    let id_sets: Vec<Array> = (1..28)
        .map(|layer| {
            let ids: Vec<i32> = (0..16).map(|i| (i * 7 + 5 * layer + 3) % 160).collect();
            Array::from_i32(&stream, &[1, 16], &ids).expect("ids")
        })
        .collect();
    // One pass over the 27 layers, summed so every layer's result is evaluated;
    // wrapping this in chain(27) ran 729 layer passes and reported 27x the
    // bytes it actually read.
    let one_pass = |down_input: &Array| {
        let mut acc: Option<Array> = None;
        for ((gate, up, down), ids) in layers.iter().zip(&id_sets) {
            let g = kernels.gather_matmul(gate, &x2048, ids).expect("gate");
            let u = kernels.gather_matmul(up, &x2048, ids).expect("up");
            let d = kernels.gather_matmul(down, down_input, ids).expect("down");
            // gate and up are [1, 16, 512], down is [1, 16, 2048]; its first
            // 512 columns make the three addable for the sum.
            let sum = g.add(&u).expect("add").add(&d.slice_axis(2, 0, 512).expect("slice")).expect("add");
            acc = Some(match acc {
                None => sum,
                Some(a) => a.add(&sum).expect("add"),
            });
        }
        acc.expect("27 layers")
    };
    let bytes = 27.0 * 16.0 * (2 * gate_len + down_len) as f64;
    // The model's down projection receives one input per slot; one shared input
    // takes the broadcast path. The weight bytes are identical, the kernel path
    // is not, so both are timed in the one run.
    let x512_slots = x512.reshape(&[1, 1, 512]).expect("reshape").tile(&[1, 16, 1]).expect("tile");
    for (label, down_input) in [("broadcast", &x512), ("per-slot", &x512_slots)] {
        let s = time(&stream, 2, 15, |_| one_pass(down_input))?;
        line(format!(
            "experts step   27 layers x 16 slots, one pass, down {label}: {:.2} ms, {:.0} GB/s over {:.0} MB",
            s * 1e3,
            bytes / s / 1e9,
            bytes / 1e6
        ));
    }
    Ok(())
}
