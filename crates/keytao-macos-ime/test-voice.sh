#!/usr/bin/env bash
set -euo pipefail

IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="$(cd "$IME_DIR/../.." && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

# Compile pure voice policy, state machine, layout, and real VoiceBarPanel drawing code
# without requiring AVFoundation, Speech, or libkeytao_core_ffi linking.
# shellcheck disable=SC2086
$SWIFTC \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -framework Cocoa \
    -framework Carbon \
    -framework QuartzCore \
    -I "$IME_DIR/../keytao-ios-ime/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    -o "$BUILD_DIR/voice-tests" \
    "$IME_DIR/Sources/KeyTaoIME/AiShortcutPolicy.swift" \
    "$IME_DIR/Sources/KeyTaoIME/GlassBackdropPolicy.swift" \
    "$IME_DIR/Sources/KeyTaoIME/ThemeFont.swift" \
    "$IME_DIR/Sources/KeyTaoIME/ImeTheme.swift" \
    "$IME_DIR/Sources/KeyTaoIME/PanelBackdrop.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceStateMachine.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceBarLayout.swift" \
    "$IME_DIR/Sources/KeyTaoIME/VoiceBarPanel.swift" \
    "$IME_DIR/Tests/VoiceTests/main.swift"

# Use an isolated temporary theme path so tests never touch ~/Library.
TEST_THEME_DIR="$BUILD_DIR/theme-home"
mkdir -p "$TEST_THEME_DIR"
KEYTAO_IME_THEME_PATH="$TEST_THEME_DIR/theme.yaml" \
KEYTAO_VOICE_BAR_RS="$WORKSPACE_DIR/crates/keytao-theme/src/voice_bar.rs" \
    "$BUILD_DIR/voice-tests"
