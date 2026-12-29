#!/usr/bin/env bash
# Decode resolved themes with the shipped sources, as the keyboard does. Built for Mac Catalyst,
# because the theme uses UIKit. Arguments: more theme JSON files.
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
xcrun --sdk macosx swiftc \
    -target "$(uname -m)-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    -o "$BUILD_DIR/theme-tests" \
    "$SOURCES/KeyTaoIOSTheme.swift" \
    "$SOURCES/KeyTaoIOSTextMetrics.swift" \
    "$SOURCES/KeyTaoIOSBundle.swift" \
    "$SOURCES/KeyTaoIOSConfig.swift" \
    "$SOURCES/KeyTaoIOSFloatingLayout.swift" \
    "$SOURCES/KeyTaoIOSKeySoundPlayer.swift" \
    "$SOURCES/KeyTaoIOSPressFx.swift" \
    "$SOURCES/KeyTaoIMEInteractionPolicy.swift" \
    "$IOS_IME_DIR/Tests/ThemeTests/main.swift"

cp "$SOURCES/Resources/default-theme-light.json" "$BUILD_DIR/"
KEYTAO_TEST_FONT_PATH="$SOURCES/Resources/keytao_icons.ttf" \
    "$BUILD_DIR/theme-tests" "$IOS_IME_DIR"/../keytao-theme/tests/fixtures/{standard,default,default-ios}-{light,dark}.json "$@"
