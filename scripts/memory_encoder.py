"""Build the optional BGE-small-zh-v1.5 memory encoder on macOS (coremltools 9)."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import subprocess

import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
import numpy as np


def checked(path, digest):
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Unexpected BAAI/bge-small-zh-v1.5 file: {path}")
    return data


def convert(source, dest):
    raw = checked(source / "model.safetensors", "354763b9b1357bc9c44f62c6be2276321081ed2567773608c0d0785b61d5a026")
    vocab = checked(source / "vocab.txt", "45bbac6b341c319adc98a532532882e91a9cefc0329aa57bac9ae761c27b291c")
    start = 8 + int.from_bytes(raw[:8], "little")
    header = json.loads(raw[8:start])

    def weight(key):
        entry = header[key]
        assert entry["dtype"] == "F32"
        return np.frombuffer(raw, "<f4", math.prod(entry["shape"]),
                             start + entry["data_offsets"][0]).reshape(entry["shape"]).astype("<f2")

    def norm(x, key):
        return mb.layer_norm(x=x, axes=[1], gamma=weight(key + ".weight"),
                             beta=weight(key + ".bias"), epsilon=np.float16(1e-6))

    def linear(x, key):
        return mb.conv(x=x, weight=weight(key + ".weight")[:, :, None, None],
                       bias=weight(key + ".bias"))

    positions = weight("embeddings.position_embeddings.weight")[:64] + weight("embeddings.token_type_embeddings.weight")[0]

    @mb.program(input_specs=[mb.TensorSpec(shape=(1, 512, 1, 64), dtype=types.fp16),
                             mb.TensorSpec(shape=(1, 1, 64, 1), dtype=types.fp16)],
                opset_version=ct.target.iOS17)
    def program(tokens, mask):
        x = norm(mb.add(x=tokens, y=positions.T[None, :, None, :].copy()), "embeddings.LayerNorm")
        for i in range(4):
            prefix = f"encoder.layer.{i}."
            q, k, v = [mb.reshape(x=linear(x, prefix + "attention.self." + name),
                                  shape=[1, 8, 64, 64]) for name in ("query", "key", "value")]
            scores = mb.matmul(x=k, y=mb.mul(x=q, y=np.float16(0.125)), transpose_x=True)
            p = mb.softmax(x=mb.add(x=scores, y=mask), axis=-2)
            context = mb.reshape(x=mb.matmul(x=v, y=p), shape=[1, 512, 1, 64])
            x = norm(mb.add(x=x, y=linear(context, prefix + "attention.output.dense")),
                     prefix + "attention.output.LayerNorm")
            hidden = mb.gelu(x=linear(x, prefix + "intermediate.dense"), mode="EXACT")
            x = norm(mb.add(x=x, y=linear(hidden, prefix + "output.dense")), prefix + "output.LayerNorm")
        return mb.identity(x=x, name="encoded")

    model = ct.convert(program, source="milinternal", minimum_deployment_target=ct.target.iOS17,
                       convert_to="mlprogram", skip_model_load=True)
    dest.mkdir(parents=True, exist_ok=True)
    package = dest / "MemoryEncoder.mlpackage"
    model.save(str(package))
    subprocess.run(["xcrun", "coremlcompiler", "compile", package, dest], check=True)
    # Native lookup avoids putting a large random gather in the accelerator graph.
    weight("embeddings.word_embeddings.weight").tofile(dest / "words.bin")
    (dest / "vocab.txt").write_bytes(vocab)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("dest", type=Path)
    args = parser.parse_args()
    convert(args.source, args.dest)
