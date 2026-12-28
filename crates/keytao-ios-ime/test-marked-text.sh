#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
CONTROLLER="$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoKeyboardViewController.swift"

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

{
    printf 'import Foundation\n'
    sed -n '/^public struct KeyTaoCandidate/,$p' "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSState.swift"
} > "$BUILD_DIR/KeyTaoIOSState.swift"

# The controller's real host-text write path, run against a fake text proxy.
# A declaration that is missing but still called fails the compile below.
{
    printf 'import Foundation\nextension MarkedTextHarness {\n'
    for decl in 'private var hostMarkedTextEnabled: Bool {' 'private var isHostTextProxyLockedBySearch: Bool {' \
        'private func withHostTextMutation<' \
        'private func insertHostText(' 'private func updateHostMarkedText(' 'private func clearHostMarkedText(' \
        'private func apply(_ state: KeyTaoImeState)' 'private func updateKeyboardState(' 'private func inputContextIsCurrent(' \
        'private func scheduleHostMarkedText(' 'private func flushPendingHostInsert('; do
        body="$(sed -n "/^    $decl/,/^    }/p" "$CONTROLLER")"
        if [ -z "$body" ]; then
            echo "test-marked-text: '$decl' not found in KeyTaoKeyboardViewController.swift" >&2
            continue
        fi
        printf '%s\n' "$body" | sed 's/^    private /    /'
    done
    printf '}\n'
} > "$BUILD_DIR/HostText.swift"

# shellcheck disable=SC2086
$SWIFTC \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -o "$BUILD_DIR/marked-text-tests" \
    "$BUILD_DIR/KeyTaoIOSState.swift" \
    "$BUILD_DIR/HostText.swift" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIMEInteractionPolicy.swift" \
    "$IOS_IME_DIR/Tests/MarkedTextTests/main.swift"

"$BUILD_DIR/marked-text-tests"
