#!/usr/bin/env python3
"""Fetch and verify the exact vendored ggml CPU files and SenseVoice LICENSE."""

import argparse
import hashlib
from pathlib import Path
import sys
import urllib.request

GGML_COMMIT = "8086439a4cea94c71a5dfb8fe4ad1546aebd640f"
GGML_BASE = f"https://raw.githubusercontent.com/ggml-org/llama.cpp/{GGML_COMMIT}"

SENSEVOICE_COMMIT = "168041843dc038c1a3f6931b56b75e744cec7579"
SENSEVOICE_BASE = f"https://raw.githubusercontent.com/QwenAudio/SenseVoice/{SENSEVOICE_COMMIT}"

GGML_FILES = [
    ("LICENSE", "ggml/LICENSE"),
    ("ggml/include/ggml.h", "ggml/include/ggml.h"),
    ("ggml/include/ggml-alloc.h", "ggml/include/ggml-alloc.h"),
    ("ggml/include/ggml-backend.h", "ggml/include/ggml-backend.h"),
    ("ggml/include/ggml-cpp.h", "ggml/include/ggml-cpp.h"),
    ("ggml/include/ggml-cpu.h", "ggml/include/ggml-cpu.h"),
    ("ggml/include/gguf.h", "ggml/include/gguf.h"),
    ("ggml/src/ggml.c", "ggml/src/ggml.c"),
    ("ggml/src/ggml.cpp", "ggml/src/ggml.cpp"),
    ("ggml/src/ggml-alloc.c", "ggml/src/ggml-alloc.c"),
    ("ggml/src/ggml-backend.cpp", "ggml/src/ggml-backend.cpp"),
    ("ggml/src/ggml-backend-meta.cpp", "ggml/src/ggml-backend-meta.cpp"),
    ("ggml/src/ggml-backend-impl.h", "ggml/src/ggml-backend-impl.h"),
    ("ggml/src/ggml-common.h", "ggml/src/ggml-common.h"),
    ("ggml/src/ggml-impl.h", "ggml/src/ggml-impl.h"),
    ("ggml/src/ggml-quants.c", "ggml/src/ggml-quants.c"),
    ("ggml/src/ggml-quants.h", "ggml/src/ggml-quants.h"),
    ("ggml/src/ggml-threading.cpp", "ggml/src/ggml-threading.cpp"),
    ("ggml/src/ggml-threading.h", "ggml/src/ggml-threading.h"),
    ("ggml/src/ggml-cpu/ggml-cpu.c", "ggml/src/ggml-cpu/ggml-cpu.c"),
    ("ggml/src/ggml-cpu/ggml-cpu.cpp", "ggml/src/ggml-cpu/ggml-cpu.cpp"),
    ("ggml/src/ggml-cpu/ggml-cpu-impl.h", "ggml/src/ggml-cpu/ggml-cpu-impl.h"),
    ("ggml/src/ggml-cpu/common.h", "ggml/src/ggml-cpu/common.h"),
    ("ggml/src/ggml-cpu/arch-fallback.h", "ggml/src/ggml-cpu/arch-fallback.h"),
    ("ggml/src/ggml-cpu/binary-ops.h", "ggml/src/ggml-cpu/binary-ops.h"),
    ("ggml/src/ggml-cpu/binary-ops.cpp", "ggml/src/ggml-cpu/binary-ops.cpp"),
    ("ggml/src/ggml-cpu/unary-ops.h", "ggml/src/ggml-cpu/unary-ops.h"),
    ("ggml/src/ggml-cpu/unary-ops.cpp", "ggml/src/ggml-cpu/unary-ops.cpp"),
    ("ggml/src/ggml-cpu/ops.h", "ggml/src/ggml-cpu/ops.h"),
    ("ggml/src/ggml-cpu/ops.cpp", "ggml/src/ggml-cpu/ops.cpp"),
    ("ggml/src/ggml-cpu/vec.h", "ggml/src/ggml-cpu/vec.h"),
    ("ggml/src/ggml-cpu/vec.cpp", "ggml/src/ggml-cpu/vec.cpp"),
    ("ggml/src/ggml-cpu/quants.h", "ggml/src/ggml-cpu/quants.h"),
    ("ggml/src/ggml-cpu/quants.c", "ggml/src/ggml-cpu/quants.c"),
    ("ggml/src/ggml-cpu/traits.h", "ggml/src/ggml-cpu/traits.h"),
    ("ggml/src/ggml-cpu/traits.cpp", "ggml/src/ggml-cpu/traits.cpp"),
    ("ggml/src/ggml-cpu/repack.h", "ggml/src/ggml-cpu/repack.h"),
    ("ggml/src/ggml-cpu/simd-mappings.h", "ggml/src/ggml-cpu/simd-mappings.h"),
    ("ggml/src/ggml-cpu/simd-gemm.h", "ggml/src/ggml-cpu/simd-gemm.h"),
    ("ggml/src/ggml-cpu/amx/amx.h", "ggml/src/ggml-cpu/amx/amx.h"),
    ("ggml/src/ggml-cpu/llamafile/sgemm.h", "ggml/src/ggml-cpu/llamafile/sgemm.h"),
    ("ggml/src/ggml-cpu/llamafile/sgemm.cpp", "ggml/src/ggml-cpu/llamafile/sgemm.cpp"),
    ("ggml/src/ggml-cpu/arch/arm/quants.c", "ggml/src/ggml-cpu/arch/arm/quants.c"),
    ("ggml/src/ggml-cpu/arch/x86/quants.c", "ggml/src/ggml-cpu/arch/x86/quants.c"),
]

SENSEVOICE_FILES = [
    ("LICENSE", "sensevoice/LICENSE"),
]


def fetch(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=30) as resp:
        return resp.read()


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="Fetch upstream and compare byte-for-byte")
    mode.add_argument("--update", action="store_true", help="Overwrite local vendored files from upstream")
    args = parser.parse_args()

    vendor_dir = Path(__file__).resolve().parent
    items = [(f"{GGML_BASE}/{src}", vendor_dir / dst) for src, dst in GGML_FILES]
    items += [(f"{SENSEVOICE_BASE}/{src}", vendor_dir / dst) for src, dst in SENSEVOICE_FILES]

    mismatches = 0
    total_bytes = 0
    for url, dst in items:
        upstream = fetch(url)
        total_bytes += len(upstream)
        if args.update:
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_bytes(upstream)
            continue
        if not dst.is_file():
            print(f"MISSING: {dst}", file=sys.stderr)
            mismatches += 1
            continue
        local = dst.read_bytes()
        if local != upstream:
            print(
                f"DIFF: {dst} (local {sha256(local)[:12]} != upstream {sha256(upstream)[:12]})",
                file=sys.stderr,
            )
            mismatches += 1

    if args.check:
        if mismatches:
            print(f"FAILED: {mismatches} vendored file(s) differ from upstream", file=sys.stderr)
            return 1
        print(f"OK: {len(items)} vendored files match upstream ({total_bytes / 1024 / 1024:.2f} MiB)")
    else:
        print(f"Updated {len(items)} vendored files ({total_bytes / 1024 / 1024:.2f} MiB)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
