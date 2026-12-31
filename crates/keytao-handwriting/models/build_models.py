#!/usr/bin/env python3
"""Rebuild the compact PP-OCRv6 handwriting recognition model files (.kthw).

Quantizes 2D (MatMul/Gemm) and 4D (Conv) float32 weight tensors to symmetric
per-output-channel int8 and packs them into a single binary container:

  Header (24 bytes, little-endian):
    - magic:        8 bytes  b"KTHW\\x01\\x00\\x00\\x00"
    - graph_len:    u32      byte length of the embedded ONNX ModelProto
    - tensor_count: u32      number of packed int8 weight tensors
    - ext_bytes:    u64      exact byte size of the expanded f32 external buffer

  Body:
    - graph_bytes:  [u8; graph_len]  ONNX graph referencing external data "w.data"
    - tensor_count packed records, each:
        - ext_offset: u64    4-byte-aligned byte offset into "w.data"
        - outer_dim:  u32    product of dims before quantization axis
        - axis_dim:   u32    size of quantization axis
        - inner_dim:  u32    product of dims after quantization axis
        - scales:     [f32; axis_dim]  little-endian per-channel scales
        - q8:         [i8; outer_dim * axis_dim * inner_dim]

On load, `keytao-handwriting` allocates one exact-size f32 buffer, expands the
int8 weights once, and passes it to `rten` via `ModelOptions::external_data`
with `enable_optimization(false)` (single thread, full float32 speed).

Each embedded ONNX graph stores its character dictionary (newline-delimited
UTF-8, excluding CTC blank index 0 and trailing space) in
`metadata_props["keytao_dict"]`.

Upstream sources (Apache-2.0, PaddleOCR / Baidu):
  - PP-OCRv6_small_rec: https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx
    * m.onnx (inference.onnx) sha256: 5435fd747c9e0efe15a96d0b378d5bd157e9492ed8fd80edf08f30d02fa24634
    * m.yml  (inference.yml)  sha256: ab078671bb49f06228eadccd34f1bb501e157f7a047095ffb943ba81512c77d1
  - PP-OCRv6_tiny_rec:  https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx
    * m.onnx (inference.onnx) sha256: 9ef676d6ed3c88256a2d92c640c44f25b0c40947e111b14b8be8f594091563e6
    * m.yml  (inference.yml)  sha256: 66170210bad538e83fff3c4a3867e547d6bf20b50d64b20347c4b913f3034ea1

Usage:
  uv run --with onnx --with numpy python3 crates/keytao-handwriting/models/build_models.py \\
      --source-dir /path/to/downloaded/models
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
from pathlib import Path

import numpy as np
import onnx
from onnx import numpy_helper

KTHW_MAGIC = b"KTHW\x01\x00\x00\x00"
EXTERNAL_DATA_NAME = "w.data"

MODELS = {
    "small": {
        "subdir": "v6s",
        "repo": "https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx",
        "onnx_candidates": ("m.onnx", "inference.onnx"),
        "yml_candidates": ("m.yml", "inference.yml"),
        "onnx_sha256": "5435fd747c9e0efe15a96d0b378d5bd157e9492ed8fd80edf08f30d02fa24634",
        "yml_sha256": "ab078671bb49f06228eadccd34f1bb501e157f7a047095ffb943ba81512c77d1",
        "output": "ppocrv6-small.kthw",
    },
    "tiny": {
        "subdir": "v6t",
        "repo": "https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx",
        "onnx_candidates": ("m.onnx", "inference.onnx"),
        "yml_candidates": ("m.yml", "inference.yml"),
        "onnx_sha256": "9ef676d6ed3c88256a2d92c640c44f25b0c40947e111b14b8be8f594091563e6",
        "yml_sha256": "66170210bad538e83fff3c4a3867e547d6bf20b50d64b20347c4b913f3034ea1",
        "output": "ppocrv6-tiny.kthw",
    },
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def parse_character_dict(path: Path) -> list[str]:
    out: list[str] = []
    in_dict = False
    with path.open(encoding="utf-8") as f:
        for line in f:
            if line.strip() == "character_dict:":
                in_dict = True
                continue
            if in_dict:
                m = re.match(r"\s*- (.*)\n?$", line)
                if not m:
                    break
                val = m.group(1)
                if val.startswith("'"):
                    val = val[1:-1].replace("''", "'")
                elif val.startswith('"'):
                    val = json.loads(val)
                if "\n" in val:
                    raise ValueError(f"Unexpected newline in dict token: {val!r}")
                out.append(val)
    if not out:
        raise ValueError(f"No character_dict entries found in {path}")
    return out


def upgrade_to_opset_13(model: onnx.ModelProto) -> None:
    for imp in model.opset_import:
        if imp.domain in ("", "ai.onnx") and imp.version < 13:
            imp.version = 13
    for i, node in enumerate(model.graph.node):
        if node.op_type in ("Squeeze", "Unsqueeze"):
            axes = None
            keep = []
            for attr in node.attribute:
                if attr.name == "axes":
                    axes = list(attr.ints)
                else:
                    keep.append(attr)
            if axes is not None:
                del node.attribute[:]
                node.attribute.extend(keep)
                axes_name = f"{node.name or node.op_type}_{i}__axes"
                model.graph.initializer.append(
                    numpy_helper.from_array(np.array(axes, dtype=np.int64), name=axes_name)
                )
                node.input.append(axes_name)


def quantize_weight_only_int8(
    src_onnx: Path,
    dict_tokens: list[str],
    out_onnx: Path,
    repo_url: str,
    src_sha256: str,
) -> None:
    model = onnx.load(str(src_onnx))
    del model.graph.value_info[:]
    upgrade_to_opset_13(model)

    out_dim = model.graph.output[0].type.tensor_type.shape.dim[-1].dim_value
    expected = len(dict_tokens) + 2  # index 0 = CTC blank, last = trailing space
    if out_dim and out_dim != expected:
        raise ValueError(f"Output dim {out_dim} != dict ({len(dict_tokens)}) + 2")

    init_names = {t.name for t in model.graph.initializer}
    consumers: dict[str, list[str]] = {}
    for node in model.graph.node:
        for inp in node.input:
            if inp in init_names:
                consumers.setdefault(inp, []).append(node.op_type)

    new_inits = []
    packed_tensors: list[tuple[int, int, int, int, bytes, bytes]] = []
    ext_bytes = 0
    for tensor in model.graph.initializer:
        arr = numpy_helper.to_array(tensor)
        ops = consumers.get(tensor.name, [])
        if (
            arr.dtype == np.float32
            and arr.ndim in (2, 4)
            and arr.size >= 128
            and any(op in ("Conv", "MatMul", "Gemm") for op in ops)
        ):
            axis = 0 if arr.ndim == 4 else 1
            reduce_axes = tuple(ax for ax in range(arr.ndim) if ax != axis)
            max_abs = np.max(np.abs(arr), axis=reduce_axes)
            scale = np.where(max_abs > 0.0, max_abs / 127.0, 1.0).astype(np.float32)
            bshape = [1] * arr.ndim
            bshape[axis] = arr.shape[axis]
            quantized = np.clip(np.rint(arr / scale.reshape(bshape)), -127, 127).astype(np.int8)
            quantized = np.ascontiguousarray(quantized, dtype=np.int8)
            scale = np.ascontiguousarray(scale, dtype="<f4")

            ext_offset = ext_bytes
            byte_len = int(arr.size) * 4
            ext_bytes += byte_len

            ext_tensor = onnx.TensorProto()
            ext_tensor.name = tensor.name
            ext_tensor.dims.extend(arr.shape)
            ext_tensor.data_type = onnx.TensorProto.FLOAT
            ext_tensor.data_location = onnx.TensorProto.EXTERNAL
            for k, v in (
                ("location", EXTERNAL_DATA_NAME),
                ("offset", str(ext_offset)),
                ("length", str(byte_len)),
            ):
                kv = ext_tensor.external_data.add()
                kv.key = k
                kv.value = v
            new_inits.append(ext_tensor)

            outer_dim = int(np.prod(arr.shape[:axis])) if axis > 0 else 1
            axis_dim = int(arr.shape[axis])
            inner_dim = int(np.prod(arr.shape[axis + 1 :])) if axis + 1 < arr.ndim else 1
            packed_tensors.append(
                (ext_offset, outer_dim, axis_dim, inner_dim, scale.tobytes(), quantized.tobytes())
            )
        else:
            new_inits.append(tensor)

    del model.graph.initializer[:]
    model.graph.initializer.extend(new_inits)

    del model.metadata_props[:]
    for key, value in (
        ("keytao_dict", "\n".join(dict_tokens)),
        ("source_repo", repo_url),
        ("source_sha256", src_sha256),
        ("license", "Apache-2.0"),
    ):
        prop = model.metadata_props.add()
        prop.key = key
        prop.value = value

    graph_bytes = model.SerializeToString()
    out_onnx.parent.mkdir(parents=True, exist_ok=True)
    with out_onnx.open("wb") as f:
        f.write(struct.pack("<8sIIQ", KTHW_MAGIC, len(graph_bytes), len(packed_tensors), ext_bytes))
        f.write(graph_bytes)
        for ext_offset, outer_dim, axis_dim, inner_dim, scale_bytes, q8_bytes in packed_tensors:
            f.write(struct.pack("<QIII", ext_offset, outer_dim, axis_dim, inner_dim))
            f.write(scale_bytes)
            f.write(q8_bytes)


def find_file(base: Path, candidates: tuple[str, ...]) -> Path:
    for name in candidates:
        p = base / name
        if p.is_file():
            return p
    raise FileNotFoundError(f"None of {candidates} found in {base}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--source-dir",
        type=Path,
        required=True,
        help="Directory containing v6s/ and v6t/ model folders",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        default=Path(__file__).resolve().parent,
        help="Output directory (defaults to this script's directory)",
    )
    parser.add_argument(
        "--skip-sha-check",
        action="store_true",
        help="Skip verifying source SHA-256 checksums",
    )
    args = parser.parse_args()

    for name, spec in MODELS.items():
        sub = args.source_dir / spec["subdir"]
        src_onnx = find_file(sub, spec["onnx_candidates"])
        src_yml = find_file(sub, spec["yml_candidates"])
        onnx_sha = sha256_file(src_onnx)
        yml_sha = sha256_file(src_yml)
        if not args.skip_sha_check:
            if onnx_sha != spec["onnx_sha256"]:
                print(
                    f"ERROR: {src_onnx} sha256 mismatch:\n  got:  {onnx_sha}\n  want: {spec['onnx_sha256']}",
                    file=sys.stderr,
                )
                return 1
            if yml_sha != spec["yml_sha256"]:
                print(
                    f"ERROR: {src_yml} sha256 mismatch:\n  got:  {yml_sha}\n  want: {spec['yml_sha256']}",
                    file=sys.stderr,
                )
                return 1
        tokens = parse_character_dict(src_yml)
        out_path = args.out_dir / spec["output"]
        quantize_weight_only_int8(src_onnx, tokens, out_path, spec["repo"], onnx_sha)
        out_sha = sha256_file(out_path)
        size = os.path.getsize(out_path)
        print(f"{name:5s}: {out_path.name}  {size:,} bytes ({size/1e6:.2f} MB)  dict={len(tokens)}  sha256={out_sha}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
