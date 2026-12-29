#!/usr/bin/env bash
set -euo pipefail

IOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$IOS_DIR/../.." && pwd)"
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/keytao-voice-service-tests.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

HEADER="$REPO_DIR/crates/keytao-speech/include/keytao_speech.h"
SHARED="$REPO_DIR/crates/keytao-ios-ime/Sources/KeyTaoIOSIME/KeyTaoIOSVoiceShared.swift"
CORE="$IOS_DIR/Runner/KeyTaoVoiceCore.swift"
RECOGNIZER="$IOS_DIR/Runner/KeyTaoVoiceRecognizer.swift"
TESTS="$IOS_DIR/scripts/VoiceServiceTests.swift"

find_host_speech_lib() {
    local candidate
    for candidate in \
        "${KEYTAO_HOST_SPEECH_LIB:-}" \
        "$REPO_DIR/target/release/libkeytao_speech.a" \
        "$REPO_DIR/target/debug/libkeytao_speech.a" \
        "$REPO_DIR/../../.worktrees/ui-skin/target/release/libkeytao_speech.a" \
        "$REPO_DIR/../../.worktrees/ui-skin/target/debug/libkeytao_speech.a"; do
        if [ -n "$candidate" ] && [ -f "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

HOST_LIB=""
if [ "${KEYTAO_VOICE_UNIT_ONLY:-0}" != "1" ] && HOST_LIB="$(find_host_speech_lib)"; then
    :
else
    HOST_LIB=""
fi

SPEECH_DIR="${KEYTAO_TEST_SPEECH_DIR:-}"
if [ -z "$SPEECH_DIR" ]; then
    for candidate in \
        "$REPO_DIR/../../.agent-runs/speech" \
        "$REPO_DIR/.agent-runs/speech"; do
        if [ -f "$candidate/zh.wav" ] && [ -f "$candidate/sensevoice-small-q8.gguf" ]; then
            SPEECH_DIR="$(cd "$candidate" && pwd)"
            break
        fi
    done
fi

if [ -n "$HOST_LIB" ]; then
    # shellcheck disable=SC2086
    $SWIFTC -O -warnings-as-errors -parse-as-library \
        -DKEYTAO_HAVE_NATIVE_SPEECH \
        -import-objc-header "$HEADER" \
        -o "$BUILD_DIR/voice-service-tests" \
        "$SHARED" \
        "$CORE" \
        "$RECOGNIZER" \
        "$TESTS" \
        "$HOST_LIB" -lc++ -framework Accelerate
    KEYTAO_TEST_SPEECH_DIR="$SPEECH_DIR" "$BUILD_DIR/voice-service-tests"
else
    # Unit-only build (no host libkeytao_speech.a required, e.g. CI).
    # shellcheck disable=SC2086
    $SWIFTC -O -warnings-as-errors -parse-as-library \
        -o "$BUILD_DIR/voice-service-tests" \
        "$SHARED" \
        "$CORE" \
        "$TESTS"
    "$BUILD_DIR/voice-service-tests"
fi
