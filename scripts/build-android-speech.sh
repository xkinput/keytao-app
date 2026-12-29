#!/usr/bin/env bash
# Build and strip Android libkeytao_speech.so for arm64-v8a, armeabi-v7a, and x86_64.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${KEYTAO_ANDROID_SPEECH_OUT:-$PROJECT_DIR/target/keytao-android-speech}"
API_LEVEL="${KEYTAO_ANDROID_API:-24}"
ABIS=(arm64-v8a armeabi-v7a x86_64)

find_ndk() {
    for candidate in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}" "${NDK_HOME:-}" \
        "${ANDROID_HOME:-}/ndk/27.0.12077973" "$HOME/Library/Android/sdk/ndk/27.0.12077973"; do
        if [ -n "$candidate" ] && [ -d "$candidate/toolchains/llvm/prebuilt" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    echo "ERROR: Android NDK not found; set ANDROID_NDK_HOME or NDK_HOME" >&2
    exit 1
}

NDK_ROOT="$(find_ndk)"
TOOLCHAIN_BIN="$(find "$NDK_ROOT/toolchains/llvm/prebuilt" -maxdepth 2 -type d -name bin | head -n 1)"
[ -n "$TOOLCHAIN_BIN" ] || { echo "ERROR: NDK llvm prebuilt bin not found" >&2; exit 1; }
STRIP="$TOOLCHAIN_BIN/llvm-strip"
READELF="$TOOLCHAIN_BIN/llvm-readelf"
AR="$TOOLCHAIN_BIN/llvm-ar"

if [ "$#" -gt 0 ]; then
    ABIS=("$@")
fi

build_abi() {
    local abi="$1"
    local rust_target clang_prefix cargo_env_target
    case "$abi" in
        arm64-v8a)
            rust_target="aarch64-linux-android"
            clang_prefix="aarch64-linux-android${API_LEVEL}"
            cargo_env_target="AARCH64_LINUX_ANDROID"
            ;;
        armeabi-v7a)
            rust_target="armv7-linux-androideabi"
            clang_prefix="armv7a-linux-androideabi${API_LEVEL}"
            cargo_env_target="ARMV7_LINUX_ANDROIDEABI"
            # The TinyASR kernels are NEON assembly, like the C++ engine. rustc leaves NEON off here.
            export CARGO_TARGET_ARMV7_LINUX_ANDROIDEABI_RUSTFLAGS="-C target-feature=+neon"
            ;;
        x86_64)
            rust_target="x86_64-linux-android"
            clang_prefix="x86_64-linux-android${API_LEVEL}"
            cargo_env_target="X86_64_LINUX_ANDROID"
            ;;
        *)
            echo "ERROR: unsupported ABI: $abi" >&2
            exit 1
            ;;
    esac

    local cc_bin="$TOOLCHAIN_BIN/${clang_prefix}-clang"
    local cxx_bin="$TOOLCHAIN_BIN/${clang_prefix}-clang++"
    local cc_target_key="${rust_target//-/_}"
    local stage_dir="$OUT_DIR/jniLibs/$abi"
    mkdir -p "$stage_dir"

    echo "==> Building libkeytao_speech.so for $abi ($rust_target, API $API_LEVEL)"
    (
        cd "$PROJECT_DIR"
        touch crates/keytao-speech/src/lib.rs crates/keytao-speech/build.rs 2>/dev/null || true
        cargo_extra_flags=(--locked)
        if [ "${KEYTAO_SPEECH_OFFLINE:-0}" = "1" ]; then
            cargo_extra_flags+=(--offline)
        fi
        env \
            "CC_${cc_target_key}=$cc_bin" \
            "CXX_${cc_target_key}=$cxx_bin" \
            "AR_${cc_target_key}=$AR" \
            "CARGO_TARGET_${cargo_env_target}_LINKER=$cc_bin" \
            cargo rustc -p keytao-speech --release "${cargo_extra_flags[@]}" --target "$rust_target" \
                --lib -- --crate-type cdylib \
                -C link-arg=-Wl,--start-group \
                -C link-arg=-lc++_static \
                -C link-arg=-lc++abi \
                -C link-arg=-Wl,--end-group \
                -C link-arg=-Wl,--no-undefined
    )

    local target_dir="${CARGO_TARGET_DIR:-$PROJECT_DIR/target}"
    case "$target_dir" in
        /*) ;;
        *) target_dir="$PROJECT_DIR/$target_dir" ;;
    esac
    local built="$target_dir/$rust_target/release/libkeytao_speech.so"
    local staged="$stage_dir/libkeytao_speech.so"
    cp "$built" "$staged"
    "$STRIP" --strip-unneeded "$staged"

    local bytes
    bytes="$(stat -c '%s' "$staged" 2>/dev/null || stat -f '%z' "$staged")"
    echo "    staged: $staged ($bytes bytes / $(awk "BEGIN { printf \"%.2f MiB\", $bytes / 1048576 }"))"

    local nm_bin="$TOOLCHAIN_BIN/llvm-nm"
    if "$nm_bin" -D -u "$staged" | grep -qE '(^|[[:space:]])(_Z|__cxa_throw|__cxa_begin_catch)'; then
        echo "ERROR: $staged has unresolved C++ ABI symbols" >&2
        "$nm_bin" -D -u "$staged" | grep -E '(^|[[:space:]])(_Z|__cxa_throw|__cxa_begin_catch)' >&2
        exit 1
    fi
    if [ "$abi" = "arm64-v8a" ] || [ "$abi" = "x86_64" ]; then
        if ! "$READELF" -lW "$staged" | awk '
            $1 == "LOAD" { count++; if ($NF !~ /^0x0*4000$/) bad = 1 }
            END { exit !count || bad }
        '; then
            echo "ERROR: $staged is not 16 KB page-aligned on every LOAD segment" >&2
            "$READELF" -lW "$staged" >&2
            exit 1
        fi
        echo "    16 KB LOAD alignment verified (0x4000 on every LOAD segment)"
    fi
}

for abi in "${ABIS[@]}"; do
    build_abi "$abi"
done
