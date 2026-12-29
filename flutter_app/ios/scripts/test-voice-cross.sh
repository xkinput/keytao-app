#!/usr/bin/env bash
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$IOS_DIR/../.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/keytao-voice-cross-tests.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

SHARED="$REPO_DIR/crates/keytao-ios-ime/Sources/KeyTaoIOSIME/KeyTaoIOSVoiceShared.swift"
KEYBOARD="$REPO_DIR/crates/keytao-ios-ime/Sources/KeyTaoIOSIME/KeyTaoIOSVoice.swift"
CORE="$IOS_DIR/Runner/KeyTaoVoiceCore.swift"
TESTS="$IOS_DIR/scripts/VoiceCrossTests.swift"

# shellcheck disable=SC2086
$SWIFTC -O -warnings-as-errors -parse-as-library \
    -o "$BUILD_DIR/voice-cross-tests" \
    "$SHARED" \
    "$KEYBOARD" \
    "$CORE" \
    "$TESTS"

"$BUILD_DIR/voice-cross-tests"
