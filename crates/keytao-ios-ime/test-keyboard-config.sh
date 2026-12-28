#!/usr/bin/env bash
# Host test for KeyTaoIOSConfig: new hint fields decode, unknown align values fall back,
# and compact landscape sizing counts asciiRows.
# KeyTaoIOSConfig.swift imports the FFI module, so that import and the FFI resolver are stripped first.
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

sed -e '/^import CKeytaoCore$/d' -e '/^enum KeyTaoIOSKeyboardConfigResolver {/,/^}/d' \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSConfig.swift" > "$BUILD_DIR/KeyTaoIOSConfig.swift"

sed -n '/^enum KeyTaoEditHintGlyphs {/,/^}/p' \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSKeyboardView.swift" > "$BUILD_DIR/KeyTaoEditHintGlyphs.swift"

# shellcheck disable=SC2086
$SWIFTC \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -o "$BUILD_DIR/keyboard-config-tests" \
    "$BUILD_DIR/KeyTaoIOSConfig.swift" \
    "$BUILD_DIR/KeyTaoEditHintGlyphs.swift" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSKeySoundPlayer.swift" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIMEInteractionPolicy.swift" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSFloatingLayout.swift" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSBundle.swift" \
    "$IOS_IME_DIR/Tests/KeyboardConfigTests/main.swift"

"$BUILD_DIR/keyboard-config-tests"
