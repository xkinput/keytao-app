#!/usr/bin/env bash
# Build and stage the KeyTao speech static library and C header for iOS targets.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAGE_ROOT="${KEYTAO_IOS_SPEECH_STAGE_ROOT:-$PROJECT_DIR/target/keytao-ios-speech}"
TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)

usage() {
    cat <<EOF
Usage: $0 [options]

Options:
  --target TARGET       Build one iOS Rust target.
  --all                 Build all supported iOS Rust targets.
  --release|--debug     Cargo profile. Defaults to release.
  -h, --help            Show this help.

Targets:
  aarch64-apple-ios
  aarch64-apple-ios-sim
  x86_64-apple-ios
EOF
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

target_to_runtime() {
    case "$1" in
        aarch64-apple-ios) echo "iphoneos-arm64" ;;
        aarch64-apple-ios-sim) echo "iphonesimulator-arm64" ;;
        x86_64-apple-ios) echo "iphonesimulator-x86_64" ;;
        *) die "unsupported iOS target: $1" ;;
    esac
}

sdk_for_target() {
    case "$1" in
        aarch64-apple-ios) echo "iphoneos" ;;
        aarch64-apple-ios-sim|x86_64-apple-ios) echo "iphonesimulator" ;;
        *) die "unsupported iOS target: $1" ;;
    esac
}

build_one() {
    local target="$1"
    local runtime_name sdk sdkroot profile_flag profile_dir source_lib stage_dir
    runtime_name="$(target_to_runtime "$target")"
    sdk="$(sdk_for_target "$target")"
    sdkroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    profile_flag="--release"
    profile_dir="release"
    if [ "$PROFILE" = "debug" ]; then
        profile_flag=""
        profile_dir="debug"
    fi

    echo "==> Building keytao-speech staticlib for $target ($runtime_name)"
    (
        cd "$PROJECT_DIR"
        touch crates/keytao-speech/src/lib.rs crates/keytao-speech/build.rs 2>/dev/null || true
        cargo_extra_flags=(--locked)
        if [ "${KEYTAO_SPEECH_OFFLINE:-0}" = "1" ]; then
            cargo_extra_flags+=(--offline)
        fi
        SDKROOT="$sdkroot" \
        IPHONEOS_DEPLOYMENT_TARGET="${IOS_DEPLOYMENT_TARGET:-15.0}" \
        cargo rustc -p keytao-speech "${cargo_extra_flags[@]}" --target "$target" $profile_flag --lib -- --crate-type staticlib
    )

    local target_dir="${CARGO_TARGET_DIR:-$PROJECT_DIR/target}"
    case "$target_dir" in
        /*) ;;
        *) target_dir="$PROJECT_DIR/$target_dir" ;;
    esac
    source_lib="$target_dir/$target/$profile_dir/libkeytao_speech.a"
    [ -f "$source_lib" ] || die "missing built static library: $source_lib"
    stage_dir="$STAGE_ROOT/$runtime_name"
    mkdir -p "$stage_dir/lib" "$stage_dir/include"
    cp "$source_lib" "$stage_dir/lib/libkeytao_speech.a"
    cp "$PROJECT_DIR/crates/keytao-speech/include/keytao_speech.h" "$stage_dir/include/keytao_speech.h"
    echo "    staged: $stage_dir/lib/libkeytao_speech.a"
}

PROFILE="release"
target=""
all_targets=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            target="${2:-}"
            [ -n "$target" ] || die "--target requires a value"
            shift 2
            ;;
        --all)
            all_targets=true
            shift
            ;;
        --release)
            PROFILE="release"
            shift
            ;;
        --debug)
            PROFILE="debug"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

command -v xcrun >/dev/null 2>&1 || die "xcrun is required to build iOS targets"

selected_targets=()
if [ "$all_targets" = true ]; then
    selected_targets=("${TARGETS[@]}")
elif [ -n "$target" ]; then
    selected_targets=("$target")
else
    selected_targets=(aarch64-apple-ios aarch64-apple-ios-sim)
fi

for selected in "${selected_targets[@]}"; do
    build_one "$selected"
done
