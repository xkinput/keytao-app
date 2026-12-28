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

# Compile ObjC exception/identity bridge, then Swift coordinator, engines,
# AudioQueue recorder, state machine, layout, and real VoiceBarPanel with
# Swift runtime exclusivity checks enabled.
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
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    -o "$BUILD_DIR/voice-tests" \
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
    "$IME_DIR/Tests/VoiceTests/main.swift"

# Use an isolated temporary theme path so tests never touch ~/Library.
TEST_THEME_DIR="$BUILD_DIR/theme-home"
mkdir -p "$TEST_THEME_DIR"
KEYTAO_IME_THEME_PATH="$TEST_THEME_DIR/theme.yaml" \
KEYTAO_VOICE_BAR_RS="$WORKSPACE_DIR/crates/keytao-theme/src/voice_bar.rs" \
    "$BUILD_DIR/voice-tests"
