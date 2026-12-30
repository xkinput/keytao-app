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

# The controller's real host-text, host-callback, composing-edit, voice-proxy and
# backspace-gesture paths, run against fake hosts. Missing declarations fail compile.
{
    printf 'import Foundation\n'
    sed -n '/^private let rimeKeySpace:/,/^private let rimeKeyDelete:/p' "$CONTROLLER" | sed 's/^private let /let /'
    printf 'extension MarkedTextHarness {\n'
    for decl in 'private var isHostTextProxyLockedBySearch: Bool {' \
        'private var embeddedCompositionEnabled: Bool {' \
        'private var hasTypingHostMarkedText: Bool {' \
        'public override func textWillChange(' \
        'public override func textDidChange(' \
        'public override func selectionWillChange(' \
        'public override func selectionDidChange(' \
        'private func resetInputContextCaches(' \
        'private func refreshInputDocumentIfNeeded(' \
        'private func withHostTextMutation<' \
        'private func insertHostText(' \
        'private func flushPendingHostInsert(' \
        'private func scheduleHostMarkedText(' \
        'private func updateHostMarkedText(' \
        'private func clearHostMarkedText(' \
        'private func apply(_ state: KeyTaoImeState)' \
        'private func applyInlineCorrection(' \
        'private func updateKeyboardState(' \
        'private func inputContextIsCurrent(' \
        'private func handleEditAction(' \
        'private func handleComposingEditAction(' \
        'private func pasteClipboard(' \
        'private func commitPendingComposition(' \
        'private func commitDirect(' \
        'private func clearCompositionBeforeEdit(' \
        'private func handleBackspace()' \
        'private func handleBackspaceGesture(' \
        'fileprivate func voiceSetMarkedText(' \
        'fileprivate func voiceUnmarkText(' \
        'fileprivate func voiceInsertText('; do
        body="$(sed -n "/^    $decl/,/^    }/p" "$CONTROLLER")"
        if [ -z "$body" ]; then
            echo "test-marked-text: '$decl' not found in KeyTaoKeyboardViewController.swift" >&2
            exit 1
        fi
        printf '%s\n' "$body" \
            | sed -E 's/^    (public override |fileprivate |private )?/    /' \
            | sed -E '/super\.(text|selection)(Will|Did)Change/d' \
            | sed 's/UITextInput?/AnyObject?/g'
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
