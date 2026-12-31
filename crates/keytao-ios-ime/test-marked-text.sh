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
        'private var hasPendingHostCommit: Bool {' \
        'private func deferHostActionIfPending(' \
        'public override func textWillChange(' \
        'public override func textDidChange(' \
        'public override func selectionWillChange(' \
        'public override func selectionDidChange(' \
        'private func resetInputContextCaches(' \
        'private func refreshInputDocumentIfNeeded(' \
        'private func withHostTextMutation<' \
        'private func rememberTextToRepeat(' \
        'private func insertHostText(' \
        'private func flushPendingHostInsert(' \
        'private func scheduleHostMarkedText(' \
        'private func updateHostMarkedText(' \
        'private func clearHostMarkedText(' \
        'private func apply(_ state: KeyTaoImeState)' \
        'private func applyInlineCorrection(' \
        'private func updateKeyboardState(' \
        'private func dismissCloudPrediction()' \
        'private func forgetHabitSuggestion(' \
        'private func inputContextIsCurrent(' \
        'private func handleEditAction(' \
        'private func handleComposingEditAction(' \
        'private func pasteClipboard(' \
        'private func commitPendingComposition(' \
        'private func commitDirect(' \
        'private func clearCompositionBeforeEdit(' \
        'private func resetCompositionBeforeBackspaceGesture(' \
        'private func deleteOneBeforeCursorForRestore(' \
        'private func moveCursor(byCharacterOffset' \
        'private func performUndo()' \
        'private func performRedo()' \
        'private func handleBackspace()' \
        'private func handleBackspaceGesture(' \
        'func keyboardViewWillEnterDirectInputPage(' \
        'private func handleExtensionHostLeave(' \
        'fileprivate func voiceSetMarkedText(' \
        'fileprivate func voiceUnmarkText(' \
        'fileprivate func voiceInsertText(' \
        'private func replaceWordCardText(' \
        'private func invalidateHandwritingReplaceIfHostDiverged(' \
        'private func commitHandwritingText(' \
        'private func replaceHandwritingText('; do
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
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoWordCardModel.swift" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIMEInteractionPolicy.swift" \
    "$IOS_IME_DIR/Tests/MarkedTextTests/main.swift"

"$BUILD_DIR/marked-text-tests"

# Verify the real KeyTaoHostTraits restricted-field list for embedded composition.
cat > "$BUILD_DIR/TraitsStubs.swift" <<'EOF'
import Foundation

enum UIReturnKeyType: Int {
    case `default`, go, google, join, next, route, search, send, yahoo, done, emergencyCall, `continue`
}
enum UIKeyboardType: Int {
    case `default`, asciiCapable, numbersAndPunctuation, URL, numberPad, phonePad, namePhonePad, emailAddress, decimalPad, twitter, webSearch, asciiCapableNumberPad
}
enum UITextAutocapitalizationType: Int { case none, words, sentences, allCharacters }
enum UITextContentType: String {
    case URL, emailAddress, password, newPassword, oneTimeCode, telephoneNumber, creditCardNumber, name
}
enum KeyTaoKeyboardLayer {
    case numbers
    var id: String { "numbers" }
}
protocol UITextDocumentProxy {
    var returnKeyType: UIReturnKeyType? { get }
    var keyboardType: UIKeyboardType? { get }
    var autocapitalizationType: UITextAutocapitalizationType? { get }
    var isSecureTextEntry: Bool? { get }
    var textContentType: UITextContentType? { get }
}
struct FakeTraitsProxy: UITextDocumentProxy {
    var returnKeyType: UIReturnKeyType? = .default
    var keyboardType: UIKeyboardType? = .default
    var autocapitalizationType: UITextAutocapitalizationType? = .sentences
    var isSecureTextEntry: Bool? = false
    var textContentType: UITextContentType? = nil
}
EOF
sed -n '/^struct KeyTaoHostTraits: Equatable {/,/^}/p' "$CONTROLLER" > "$BUILD_DIR/HostTraits.swift"
cat > "$BUILD_DIR/main.swift" <<'EOF'
import Foundation

var traitFailures: [String] = []
var traitChecks = 0
func checkTraits(_ name: String, _ actual: Bool, _ expected: Bool) {
    traitChecks += 1
    if actual != expected {
        traitFailures.append("FAIL [\(name)]: got \(actual) expected \(expected)")
    }
}

checkTraits("default-field", KeyTaoHostTraits(proxy: FakeTraitsProxy()).allowsEmbeddedComposition, true)
checkTraits("asciiCapable-field", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .asciiCapable)).allowsEmbeddedComposition, true)
checkTraits("twitter-field", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .twitter)).allowsEmbeddedComposition, true)
checkTraits("name-contentType", KeyTaoHostTraits(proxy: FakeTraitsProxy(textContentType: .name)).allowsEmbeddedComposition, true)
checkTraits("secure-entry", KeyTaoHostTraits(proxy: FakeTraitsProxy(isSecureTextEntry: true)).allowsEmbeddedComposition, false)
checkTraits("webSearch-address-bar", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .webSearch)).allowsEmbeddedComposition, false)
checkTraits("url-keyboardType", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .URL)).allowsEmbeddedComposition, false)
checkTraits("email-keyboardType", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .emailAddress)).allowsEmbeddedComposition, false)
checkTraits("numbersAndPunctuation", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .numbersAndPunctuation)).allowsEmbeddedComposition, false)
checkTraits("numberPad", KeyTaoHostTraits(proxy: FakeTraitsProxy(keyboardType: .numberPad)).allowsEmbeddedComposition, false)
checkTraits("visible-password", KeyTaoHostTraits(proxy: FakeTraitsProxy(isSecureTextEntry: false, textContentType: .password)).allowsEmbeddedComposition, false)
checkTraits("newPassword", KeyTaoHostTraits(proxy: FakeTraitsProxy(isSecureTextEntry: false, textContentType: .newPassword)).allowsEmbeddedComposition, false)
checkTraits("oneTimeCode", KeyTaoHostTraits(proxy: FakeTraitsProxy(textContentType: .oneTimeCode)).allowsEmbeddedComposition, false)
checkTraits("email-textContentType", KeyTaoHostTraits(proxy: FakeTraitsProxy(textContentType: .emailAddress)).allowsEmbeddedComposition, false)
checkTraits("url-textContentType", KeyTaoHostTraits(proxy: FakeTraitsProxy(textContentType: .URL)).allowsEmbeddedComposition, false)
checkTraits("telephoneNumber", KeyTaoHostTraits(proxy: FakeTraitsProxy(textContentType: .telephoneNumber)).allowsEmbeddedComposition, false)
checkTraits("creditCardNumber", KeyTaoHostTraits(proxy: FakeTraitsProxy(textContentType: .creditCardNumber)).allowsEmbeddedComposition, false)

if traitFailures.isEmpty {
    print("host traits embedded tests passed (\(traitChecks) checks)")
} else {
    traitFailures.forEach { print($0) }
    exit(1)
}
EOF
# shellcheck disable=SC2086
$SWIFTC \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -o "$BUILD_DIR/host-traits-tests" \
    "$BUILD_DIR/TraitsStubs.swift" \
    "$BUILD_DIR/HostTraits.swift" \
    "$BUILD_DIR/main.swift"
"$BUILD_DIR/host-traits-tests"
