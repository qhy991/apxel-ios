"""Export a local 32-layer Whisper large-v3-turbo encoder for device profiling.

prepare runs in the MLX Audio environment, export in the Core ML Tools environment.
No audio, feature tensors or weights are shipped with the app.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path

import numpy as np

WINDOWS = (384, 512, 1500)


def prepare(folder, audio, destination, steps):
    os.environ["HF_HUB_OFFLINE"] = "1"
    import mlx.core as mx
    import mlx.nn as nn
    from mlx_audio.stt.utils import load_audio, load_model
    from mlx_audio.stt.models.whisper.audio import SAMPLE_RATE, N_SAMPLES, log_mel_spectrogram

    samples = load_audio(str(audio), sr=SAMPLE_RATE)
    # Leave 0.5 s after the utterance on the experimental shorter window.
    if samples.ndim != 1 or not 0 < samples.size <= (320 * steps - (8000 if steps < 1500 else 0)):
        raise ValueError("Use a shorter mono recording or the full 1500-position window")
    encoder = load_model(str(folder), lazy=False, strict=True).encoder
    mel = log_mel_spectrogram(samples, n_mels=128, padding=N_SAMPLES)[:2 * steps].astype(mx.float16)
    pos = encoder._positional_embedding[:steps]
    x = nn.gelu(encoder.conv2(nn.gelu(encoder.conv1(mel[None])))) + pos
    for block in encoder.blocks:
        x = block(x)[0]
    reference = encoder.ln_post(x)
    if len(encoder.blocks) != 32 or reference.shape != (1, steps, 1280):
        raise ValueError("Unexpected encoder geometry")
    destination.mkdir(parents=True, exist_ok=False)
    np.save(destination / "positions.npy", np.array(pos))
    digest = hashlib.sha256()
    for name, values in (("mel", mel), ("reference", reference[0])):
        data = np.asarray(values, dtype="<f2").T.copy()
        digest.update(data)
        data.tofile(destination / f"{name}.f16")
    metadata = dict(samples16k=int(samples.size), tensorSHA256=digest.hexdigest())
    (destination / "sample.json").write_text(json.dumps(metadata))


def export(folder, destination, compressed, packed, sdpa):
    import coremltools as ct
    from coremltools.converters.mil.mil import Builder as mb, types
    from safetensors import safe_open
    from whisper_ane import affine

    target = ct.target.iOS18 if compressed or sdpa else ct.target.iOS17
    pos = np.load(destination / "positions.npy", allow_pickle=False)
    steps = len(pos)
    if (steps not in WINDOWS or pos.shape != (steps, 1280) or pos.dtype != np.float16
            or not np.isfinite(pos).all()):
        raise ValueError("Invalid position tensor")
    output = destination / ("Encoder.packed" if packed else "Encoder.mlpackage")
    if (destination / "Encoder.mlpackage").exists() or (destination / "Encoder.packed").exists():
        raise FileExistsError(output)
    with safe_open(str(folder / "model.safetensors"), framework="np") as ck:
        def norm(x, prefix):
            return mb.layer_norm(x=x, axes=[1], gamma=ck.get_tensor(prefix + ".weight"),
                                 beta=ck.get_tensor(prefix + ".bias"), epsilon=np.float16(1e-5))

        def block(x, index):
            def project(h, name):
                q, scale, bias, offset = affine(ck, name, index)
                if compressed:
                    # MLX uses scale*q + bias. MIL uses scale*(q - zero_point).
                    if not np.all(scale):
                        raise ValueError("Zero scale in affine weight group")
                    zero = -bias / scale
                    if not np.isfinite(zero).all():
                        raise ValueError("Cannot represent this affine offset")
                    w = mb.constexpr_blockwise_shift_scale(
                        data=q.astype(types.nptype_from_builtin(types.uint4))[:, :, None, None],
                        scale=scale[:, :, None, None], offset=zero[:, :, None, None])
                else:
                    w = q.reshape(*scale.shape, 64).astype(np.float32) * scale[..., None] + bias[..., None]
                    w = w.astype(np.float16).reshape(*q.shape, 1, 1)
                return mb.conv(x=h, weight=w, bias=offset)

            prefix = f"encoder.blocks.{index}."
            normalized = norm(x, prefix + "attn_ln")

            def heads(key):
                h = project(normalized, "attn." + key)
                if sdpa:
                    # SDPA scales once internally and expects [batch, heads, time, depth].
                    return mb.transpose(x=mb.reshape(x=h, shape=[1, 20, 64, steps]), perm=[0, 1, 3, 2])
                if key != "value":
                    h = mb.mul(x=h, y=np.float16(64 ** -0.25))
                return mb.reshape(x=h, shape=[1, 20, 64, steps])

            query, key, value = map(heads, ("query", "key", "value"))
            if sdpa:
                attended = mb.scaled_dot_product_attention(query=query, key=key, value=value)
                attended = mb.transpose(x=attended, perm=[0, 1, 3, 2])
            else:
                scores = mb.matmul(x=key, y=query, transpose_x=True)
                attended = mb.matmul(x=value, y=mb.softmax(x=scores, axis=-2))
            merged = mb.reshape(x=attended, shape=[1, 1280, 1, steps])
            x = mb.add(x=x, y=project(merged, "attn.out"))
            h = project(norm(x, prefix + "mlp_ln"), "mlp1")
            return mb.add(x=x, y=project(mb.gelu(x=h, mode="EXACT"), "mlp2"))

        @mb.program(input_specs=[mb.TensorSpec(shape=(1, 128, 1, 2 * steps), dtype=types.fp16)],
                    opset_version=target)
        def program(x):
            for stride in (1, 2):
                key = f"encoder.conv{stride}"
                w = ck.get_tensor(key + ".weight").transpose(0, 2, 1)[:, :, None, :].copy()
                h = mb.conv(x=x, weight=w, bias=ck.get_tensor(key + ".bias"),
                            strides=[1, stride], pad_type="custom", pad=[0, 0, 1, 1])
                x = mb.gelu(x=h, mode="EXACT")
            x = mb.add(x=x, y=pos.T[None, :, None, :].copy())
            for i in range(32):
                x = block(x, i)
            return mb.identity(x=norm(x, "encoder.ln_post"), name="y")

    model = ct.convert(program, source="milinternal", minimum_deployment_target=target,
                       convert_to="mlprogram", skip_model_load=True)
    if packed:
        from tempfile import TemporaryDirectory
        from whisper_pack import pack_encoder
        with TemporaryDirectory(dir=destination) as temporary:
            package = Path(temporary) / "Encoder.mlpackage"
            model.save(str(package))
            pack_encoder(package, folder / "model.safetensors", output)
    else:
        model.save(str(output))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    prep = commands.add_parser("prepare")
    prep.add_argument("audio", type=Path)
    prep.add_argument("--steps", type=int, choices=WINDOWS, default=1500)
    build = commands.add_parser("export")
    build.add_argument("--sdpa", action="store_true", help="Use iOS 18 scaled dot-product attention")
    storage = build.add_mutually_exclusive_group()
    storage.add_argument("--packed", action="store_true", help="Ship Q4 and restore FP16 once on device")
    storage.add_argument("--q4", action="store_true", help="Use iOS 18 blockwise uint4 storage")
    for command in (prep, build):
        command.add_argument("checkpoint", type=Path)
        command.add_argument("directory", type=Path)
    args = parser.parse_args()
    cfg = json.loads((args.checkpoint / "config.json").read_text())
    expected = dict(n_mels=128, n_audio_ctx=1500, n_audio_state=1280, n_audio_head=20, n_audio_layer=32)
    if (any(cfg.get(key) != value for key, value in expected.items())
            or cfg.get("quantization", {}).get("bits") != 4
            or cfg["quantization"].get("group_size") != 64):
        parser.error("Expected Whisper Large v3 Turbo MLX 4-bit, group size 64")
    if args.action == "prepare":
        prepare(args.checkpoint, args.audio, args.directory, args.steps)
    else:
        export(args.checkpoint, args.directory, args.q4, args.packed, args.sdpa)


if __name__ == "__main__":
    main()
