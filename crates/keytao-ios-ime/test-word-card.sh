#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

# shellcheck disable=SC2086
$SWIFTC \
    -o "$BUILD_DIR/word-card-tests" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoWordCardModel.swift" \
    "$IOS_IME_DIR/Tests/WordCardTests/main.swift"

"$BUILD_DIR/word-card-tests"
