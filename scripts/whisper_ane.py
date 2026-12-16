"""Probe the first Whisper encoder MLP on Apple silicon with synthetic activations."""
import argparse
import json
import math
import time
from pathlib import Path

import coremltools as ct
import numpy as np
from coremltools.converters.mil.mil import Builder as mb, types
from coremltools.models.compute_plan import MLComputePlan
from safetensors import safe_open


def affine(checkpoint, name, block):
    """MLX affine Q4, eight low-to-high nibbles per uint32, groups of 64."""
    key = f"encoder.blocks.{block}." + name
    packed, scale, bias = [
        checkpoint.get_tensor(key + "." + suffix)
        for suffix in ("weight", "scales", "biases")
    ]
    offset = None if name == "attn.key" else checkpoint.get_tensor(key + ".bias")
    if (packed.dtype != np.uint32 or len(packed.shape) != 2 or packed.shape[1] % 8
            or scale.shape != (packed.shape[0], packed.shape[1] // 8) or bias.shape != scale.shape
            or (offset is not None and offset.shape != (packed.shape[0],))):
        raise ValueError("Expected MLX affine 4-bit weights with group size 64")
    q = ((packed[..., None] >> np.arange(0, 32, 4, dtype=np.uint32)) & 15)
    return q.reshape(len(packed), -1).astype(np.uint8), scale, bias, offset


def linear(checkpoint, name):
    q, scale, bias, offset = affine(checkpoint, name, 0)
    grouped = q.astype(np.float32).reshape(*scale.shape, 64)
    weight = grouped * scale[..., None] + bias[..., None]
    return weight.astype(np.float16).reshape(*q.shape, 1, 1), offset


def convert(path):
    with safe_open(path, framework="np") as ckpt:
        w1, b1 = linear(ckpt, "mlp1")
        w2, b2 = linear(ckpt, "mlp2")
    if w1.shape != (5120, 1280, 1, 1) or w2.shape != (1280, 5120, 1, 1):
        raise ValueError("Expected the Whisper Large V3 Turbo MLX 4-bit checkpoint")

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 1280, 1, 1500), dtype=types.fp16)],
                opset_version=ct.target.iOS17)
    def program(x):
        hidden = mb.conv(x=x, weight=w1, bias=b1)
        return mb.conv(x=mb.gelu(x=hidden, mode="EXACT"), weight=w2, bias=b2, name="y")

    model = ct.convert(program, source="milinternal", minimum_deployment_target=ct.target.iOS17,
                       convert_to="mlprogram", compute_units=ct.ComputeUnit.CPU_ONLY)

    def reference(inputs):
        x = inputs["x"][0, :, 0].astype(np.float32)

        def project(w, z, bias):
            return np.einsum("ij,jk->ik", w[:, :, 0, 0].astype(np.float32), z) + bias[:, None]

        h = project(w1, x, b1)
        erf = np.fromiter(map(math.erf, (h / np.sqrt(2.)).flat), dtype=np.float32, count=h.size)
        y = project(w2, h * (1 + erf.reshape(h.shape)) * 0.5, b2)
        return y[None, :, None, :]

    return model, reference


def inspect(model, units):
    plan = MLComputePlan.load_from_path(model.get_compiled_model_path(), compute_units=units)
    ops = plan.model_structure.program.functions["main"].block.operations
    result = []
    for op in ops:
        if op.operator_name.split(".")[-1] == "const":
            continue
        usage = plan.get_compute_device_usage_for_mlprogram_operation(op)
        result.append([op.operator_name, type(usage.preferred_compute_device).__name__ if usage else None])
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("weights", type=Path)
    parser.add_argument("--export", type=Path, help="Save a local .mlpackage for Xcode profiling")
    args = parser.parse_args()
    base, fp32 = convert(str(args.weights))
    if args.export:
        if args.export.exists() or args.export.suffix != ".mlpackage":
            parser.error("Choose a new .mlpackage path")
        base.save(str(args.export))
    inputs = {"x": np.random.default_rng(42).normal(size=(1, 1280, 1, 1500)).astype(np.float16)}
    reference = fp32(inputs)
    if not np.isfinite(reference).all():
        raise ValueError("Non-finite reference")
    for units in (ct.ComputeUnit.CPU_ONLY, ct.ComputeUnit.CPU_AND_NE, ct.ComputeUnit.ALL):
        model = ct.models.CompiledMLModel(base.get_compiled_model_path(), compute_units=units)
        operations = inspect(base, units)
        output = model.predict(inputs)["y"].astype(np.float32)
        error = np.linalg.norm(output - reference) / np.linalg.norm(reference)
        if not np.isfinite(error):
            raise ValueError("Non-finite output")
        latencies = []
        for _ in range(20):
            start = time.perf_counter()
            model.predict(inputs)
            latencies.append(1000 * (time.perf_counter() - start))
        print(json.dumps(dict(units=units.name, operations=operations, relative_l2=float(error),
                              median_ms=float(np.median(latencies)), p95_ms=float(np.percentile(latencies, 95)))))


if __name__ == "__main__":
    main()
