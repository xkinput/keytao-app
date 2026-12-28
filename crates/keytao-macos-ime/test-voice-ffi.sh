#!/usr/bin/env bash
set -euo pipefail

IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="$(cd "$IME_DIR/../.." && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
CLANG="clang"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
    CLANG="xcrun clang"
fi

VENDOR_DIR="$WORKSPACE_DIR/vendor/librime/macos-universal"
if [ -f "$VENDOR_DIR/env.sh" ]; then
    # shellcheck disable=SC1090
    source "$VENDOR_DIR/env.sh"
fi
if [ -z "${RIME_INCLUDE_DIR:-}" ] || [ -z "${RIME_LIB_DIR:-}" ]; then
    for prefix in "${RIME_PREFIX:-}" "$VENDOR_DIR" "/opt/homebrew/opt/librime" "/usr/local/opt/librime"; do
        [ -n "$prefix" ] || continue
        if [ -f "$prefix/include/rime_api.h" ] && compgen -G "$prefix/lib/librime*.dylib" >/dev/null; then
            export RIME_INCLUDE_DIR="${RIME_INCLUDE_DIR:-$prefix/include}"
            export RIME_LIB_DIR="${RIME_LIB_DIR:-$prefix/lib}"
            break
        fi
    done
fi
if [ ! -f "${RIME_INCLUDE_DIR:-}/rime_api.h" ] || ! compgen -G "${RIME_LIB_DIR:-}/librime*.dylib" >/dev/null; then
    echo "ERROR: librime development files were not found." >&2
    exit 1
fi
export BINDGEN_EXTRA_CLANG_ARGS="${BINDGEN_EXTRA_CLANG_ARGS:-} -I$RIME_INCLUDE_DIR"

CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$WORKSPACE_DIR/target}"
FFI_LIB_DIR="${KEYTAO_CORE_FFI_DIR:-$CARGO_TARGET_DIR/debug}"
FFI_DYLIB="$FFI_LIB_DIR/libkeytao_core_ffi.dylib"

needs_ffi_build=0
if [ ! -f "$FFI_DYLIB" ]; then
    needs_ffi_build=1
elif [ "$WORKSPACE_DIR/crates/keytao-core-ffi/src/voice.rs" -nt "$FFI_DYLIB" ] \
    || [ "$WORKSPACE_DIR/crates/keytao-core-ffi/src/lib.rs" -nt "$FFI_DYLIB" ] \
    || [ "$WORKSPACE_DIR/crates/keytao-voice/src/client.rs" -nt "$FFI_DYLIB" ]; then
    needs_ffi_build=1
fi

if [ "$needs_ffi_build" -eq 1 ]; then
    touch "$WORKSPACE_DIR/crates/keytao-core-ffi/src/lib.rs" \
        "$WORKSPACE_DIR/crates/keytao-voice/src/lib.rs" 2>/dev/null || true
    cargo build --manifest-path "$WORKSPACE_DIR/Cargo.toml" \
        -p keytao-core-ffi \
        --target-dir "$CARGO_TARGET_DIR"
fi

HEADER_DIR="$BUILD_DIR/CKeytaoCore"
mkdir -p "$HEADER_DIR"
cp "$WORKSPACE_DIR/crates/keytao-core-ffi/include/keytao_core.h" "$HEADER_DIR/"
cat > "$HEADER_DIR/module.modulemap" << 'MMEOF'
module CKeytaoCore [system] {
  header "keytao_core.h"
  link "keytao_core_ffi"
  export *
}
MMEOF

# Compile ObjC exception/identity bridge, then link coordinator + SenseVoiceEngine
# + LiveSenseVoiceFFI against the REAL libkeytao_core_ffi.dylib with Swift runtime
# exclusivity checks enabled.
# shellcheck disable=SC2086
$CLANG -fobjc-arc -fobjc-arc-exceptions -g -c \
    "$IME_DIR/Sources/KeyTaoIME/VoiceObjCBridge.m" \
    -o "$BUILD_DIR/VoiceObjCBridge.o"
# shellcheck disable=SC2086
$SWIFTC \
    -DDEBUG \
    -enforce-exclusivity=checked \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -framework Cocoa \
    -framework Carbon \
    -framework QuartzCore \
    -framework InputMethodKit \
    -framework AVFoundation \
    -framework AudioToolbox \
    -framework Speech \
    -framework CoreAudio \
    -I "$HEADER_DIR" \
    -L "$FFI_LIB_DIR" \
    -lkeytao_core_ffi \
    -Xlinker -rpath -Xlinker "$FFI_LIB_DIR" \
    -Xlinker -rpath -Xlinker "$RIME_LIB_DIR" \
    -o "$BUILD_DIR/voice-ffi-tests" \
    "$BUILD_DIR/VoiceObjCBridge.o" \
    "$IME_DIR/Sources/KeyTaoIME/AiShortcutPolicy.swift" \
    "$IME_DIR/Sources/KeyTaoIME/GlassBackdropPolicy.swift" \
    "$IME_DIR/Sources/KeyTaoIME/ThemeFont.swift" \
    "$IME_DIR/Sources/KeyTaoIME/ImeTheme.swift" \
    "$IME_DIR/Sources/KeyTaoIME/PanelBackdrop.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceStateMachine.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceAudioRecorder.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceEngines.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceBarLayout.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceBarPanel.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceDictationCoordinator.swift" \
    "$IME_DIR/Tests/VoiceFFITests/main.swift"

# Use isolated temp directories so tests never touch ~/Library.
TEST_THEME_DIR="$BUILD_DIR/theme-home"
mkdir -p "$TEST_THEME_DIR"
DYLD_LIBRARY_PATH="$FFI_LIB_DIR:$RIME_LIB_DIR" \
KEYTAO_IME_THEME_PATH="$TEST_THEME_DIR/theme.yaml" \
    "$BUILD_DIR/voice-ffi-tests"
