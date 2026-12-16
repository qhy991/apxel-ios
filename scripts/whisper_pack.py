"""Lossless transport for the FP16 Whisper encoder exported by whisper_encoder.

Only replace exact byte matches. All other bytes of the original weight blob
are literal, including alignment, headers, and weights folded by the converter.
"""
import hashlib
import json
import mmap
import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

import numpy as np
from safetensors import safe_open
from whisper_ane import affine


def pack_encoder(source: Path, checkpoint: Path, destination: Path):
    if destination.exists():
        raise FileExistsError(destination)
    root = source / "Data/com.apple.CoreML"
    with TemporaryDirectory(dir=destination.parent) as temporary:
        out = Path(temporary)
        shutil.copyfile(source / "Manifest.json", out / "Manifest.json")
        shutil.copyfile(root / "model.mlmodel", out / "model.mlmodel")
        with (root / "weights/weight.bin").open("rb") as handle, \
                mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ) as blob, \
                safe_open(str(checkpoint), framework="np") as ck, (out / "payload.bin").open("wb") as payload:
            cursor = 0
            matrices = []
            for block in range(32):
                for name in ("attn.query", "attn.key", "attn.value", "attn.out", "mlp1", "mlp2"):
                    codes, scales, biases, _ = affine(ck, name, block)
                    q = codes.reshape(-1, 64)
                    dense = (q.astype(np.float32) * scales.reshape(-1, 1) + biases.reshape(-1, 1)).astype("<f2")
                    # Core ML Tools may fold attention scaling into Q and K.
                    folded = False
                    start = blob.find(dense[:4].tobytes(), cursor, cursor + 32 * 1024**2)
                    if start < 0 and name in ("attn.query", "attn.key"):
                        folded = True
                        dense *= np.float16(64 ** -0.25)
                        start = blob.find(dense[:4].tobytes(), cursor, cursor + 32 * 1024**2)
                    if start < 0 or blob[start:start + dense.nbytes] != dense.tobytes():
                        raise ValueError(f"Unexpected FP16 layout at {block}.{name}. Use the regular export.")
                    matrices.append(dict(literal=start - cursor, groups=len(q), scaled=folded))
                    payload.write(blob[cursor:start])
                    # 36 bytes per group. Two little-endian half floats and 64 low-nibble-first codes.
                    groups = np.empty((len(q), 36), dtype=np.uint8)
                    groups[:, :2] = scales.astype("<f2").view(np.uint8).reshape(-1, 2)
                    groups[:, 2:4] = biases.astype("<f2").view(np.uint8).reshape(-1, 2)
                    groups[:, 4:] = q[:, 0::2] | (q[:, 1::2] << 4)
                    payload.write(groups.tobytes())
                    cursor = start + dense.nbytes
            payload.write(blob[cursor:])
            layout = dict(version=1, sha256=hashlib.sha256(blob).hexdigest(), matrices=matrices,
                          trailing=len(blob) - cursor)
            (out / "layout.json").write_text(json.dumps(layout))
        out.rename(destination)
