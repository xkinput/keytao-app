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
    -o "$BUILD_DIR/candidate-ai-row-tests" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoCandidateAiRowModel.swift" \
    "$IOS_IME_DIR/Tests/CandidateAiRowTests/main.swift"

"$BUILD_DIR/candidate-ai-row-tests"
