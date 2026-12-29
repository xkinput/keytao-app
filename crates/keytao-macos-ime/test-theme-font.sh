#!/usr/bin/env bash
set -euo pipefail

IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

# shellcheck disable=SC2086
$SWIFTC \
    -framework Cocoa \
    -I "$IME_DIR/../keytao-ios-ime/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    -o "$BUILD_DIR/theme-font-tests" \
    "$IME_DIR/Sources/KeyTaoIME/ThemeFont.swift" \
    "$IME_DIR/Sources/KeyTaoIME/ImeTheme.swift" \
    "$IME_DIR/Tests/ThemeFontTests/main.swift"

KEYTAO_TEST_FONT_PATH="$IME_DIR/../keytao-ios-ime/Sources/KeyTaoIOSIME/Resources/keytao_icons.ttf" \
KEYTAO_TEST_THEME_FONTS="$IME_DIR/../../flutter_app/test/fixtures/fonts" \
    "$BUILD_DIR/theme-font-tests"
