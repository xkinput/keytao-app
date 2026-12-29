#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS_IME_DIR="$PROJECT_DIR/crates/keytao-ios-ime"
HEADER="$PROJECT_DIR/crates/keytao-core-ffi/include/keytao_core.h"
IOS_INFO_PLIST="$PROJECT_DIR/flutter_app/ios/Runner/Info.plist"
IOS_PRIVACY_PLIST="$PROJECT_DIR/flutter_app/ios/Runner/PrivacyInfo.xcprivacy"
KEYBOARD_INFO_PLIST="$PROJECT_DIR/flutter_app/ios/KeyTaoKeyboard/Info.plist"
KEYBOARD_PRIVACY_PLIST="$PROJECT_DIR/flutter_app/ios/KeyTaoKeyboard/PrivacyInfo.xcprivacy"
APP_ENTITLEMENTS="$PROJECT_DIR/flutter_app/ios/Runner/Runner.entitlements"
KEYBOARD_ENTITLEMENTS="$PROJECT_DIR/flutter_app/ios/KeyTaoKeyboard/KeyTaoKeyboard.entitlements"
SDK="${KEYTAO_IOS_SDK:-iphonesimulator}"
HOST_ARCH="$(uname -m)"
if [ "$HOST_ARCH" = "arm64" ]; then
    DEFAULT_SWIFT_TARGET="arm64-apple-ios15.0-simulator"
    DEFAULT_RUST_TARGET="aarch64-apple-ios-sim"
else
    DEFAULT_SWIFT_TARGET="x86_64-apple-ios15.0-simulator"
    DEFAULT_RUST_TARGET="x86_64-apple-ios"
fi
TARGET="${KEYTAO_IOS_SWIFT_TARGET:-$DEFAULT_SWIFT_TARGET}"
RUST_TARGET="${KEYTAO_IOS_RUST_TARGET:-$DEFAULT_RUST_TARGET}"

if ! command -v xcrun >/dev/null 2>&1; then
    echo "ERROR: xcrun is required for iOS Swift typecheck." >&2
    exit 1
fi

if [ ! -f "$HEADER" ]; then
    echo "ERROR: missing FFI header: $HEADER" >&2
    echo "Run: cargo check -p keytao-core-ffi" >&2
    exit 1
fi

SDKROOT="$(xcrun --sdk "$SDK" --show-sdk-path)"

if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$IOS_INFO_PLIST" "$IOS_PRIVACY_PLIST" "$KEYBOARD_INFO_PLIST" "$KEYBOARD_PRIVACY_PLIST" "$APP_ENTITLEMENTS" "$KEYBOARD_ENTITLEMENTS" >/dev/null
fi

if [ "$(/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "$IOS_INFO_PLIST" 2>/dev/null || true)" != "用于语音输入，声音只在本机识别" ]; then
    echo "ERROR: Runner Info.plist is missing the expected NSMicrophoneUsageDescription." >&2
    exit 1
fi
if ! /usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$IOS_INFO_PLIST" 2>/dev/null | grep -Fq 'audio'; then
    echo "ERROR: Runner Info.plist UIBackgroundModes must include audio." >&2
    exit 1
fi

echo "Checking Swift iOS keyboard sources"
(
    cd "$IOS_IME_DIR"
    xcrun --sdk "$SDK" swiftc \
        -typecheck \
        -target "$TARGET" \
        -sdk "$SDKROOT" \
        -I Sources/CKeytaoCore \
        Sources/KeyTaoIOSIME/*.swift
)
"$IOS_IME_DIR/test-touch-rollover.sh"
"$IOS_IME_DIR/test-interaction-policy.sh"
"$IOS_IME_DIR/test-floating-layout.sh"
"$IOS_IME_DIR/test-voice.sh"
KEYTAO_VOICE_UNIT_ONLY=1 "$PROJECT_DIR/flutter_app/ios/scripts/test-voice-service.sh"
"$PROJECT_DIR/flutter_app/ios/scripts/test-voice-cross.sh"
APP_GROUP_TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$APP_GROUP_TEST_DIR"' EXIT
cat > "$APP_GROUP_TEST_DIR/main.c" <<'EOF'
int main(void) { return 0; }
EOF
cat > "$APP_GROUP_TEST_DIR/entitlements.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>com.apple.security.application-groups</key>
    <array>
        <string>group.test.one</string>
        <string>group.test.two</string>
    </array>
</dict>
</plist>
EOF
xcrun --sdk macosx clang -arch arm64 -arch x86_64 -o "$APP_GROUP_TEST_DIR/with-entitlements" "$APP_GROUP_TEST_DIR/main.c"
cp "$APP_GROUP_TEST_DIR/with-entitlements" "$APP_GROUP_TEST_DIR/without-entitlements"
codesign --force --sign - --entitlements "$APP_GROUP_TEST_DIR/entitlements.plist" "$APP_GROUP_TEST_DIR/with-entitlements"
codesign --force --sign - "$APP_GROUP_TEST_DIR/without-entitlements"
xcrun swiftc -o "$APP_GROUP_TEST_DIR/check" \
    "$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSAppGroup.swift" \
    "$IOS_IME_DIR/Tests/AppGroupTests/main.swift"
"$APP_GROUP_TEST_DIR/check" "$APP_GROUP_TEST_DIR/with-entitlements" \
    "$APP_GROUP_TEST_DIR/without-entitlements" "$APP_GROUP_TEST_DIR/main.c"

# Apple requires every custom keyboard to offer a way out to another keyboard.
# The effective layout comes from user-editable keyboard.yaml, so the guarantee
# has to live in the view: assert the switch key is injected, that the layout
# path really consumes needsInputModeSwitchKey, and that both the short tap and
# the long press entry points exist.
echo "Checking custom keyboard switch-key requirement"
KEYBOARD_VIEW="$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoIOSKeyboardView.swift"
KEYBOARD_VC="$IOS_IME_DIR/Sources/KeyTaoIOSIME/KeyTaoKeyboardViewController.swift"
if ! grep -q 'func applyInputModeSwitchKey' "$KEYBOARD_VIEW"; then
    echo "ERROR: KeyTaoIOSKeyboardView must inject a keyboardPicker key into the active layout." >&2
    exit 1
fi
if ! grep -q 'return applyInputModeSwitchKey(to: ' "$KEYBOARD_VIEW"; then
    echo "ERROR: activeRows() must run the layout through applyInputModeSwitchKey()." >&2
    exit 1
fi
if ! grep -q 'guard showsInputModeSwitchKey' "$KEYBOARD_VIEW" &&
    ! grep -q 'if showsInputModeSwitchKey' "$KEYBOARD_VIEW"; then
    echo "ERROR: showsInputModeSwitchKey is stored but never read; the switch key would disappear." >&2
    exit 1
fi
if ! grep -q 'handleInputModeList(from:with:)' "$KEYBOARD_VC"; then
    echo "ERROR: the switch key must expose handleInputModeList(from:with:) for the keyboard picker." >&2
    exit 1
fi
if ! grep -q 'advanceToNextInputMode()' "$KEYBOARD_VC"; then
    echo "ERROR: keyboardPicker commands must call advanceToNextInputMode()." >&2
    exit 1
fi

runtime_root="${KEYTAO_IOS_RIME_ROOT:-$PROJECT_DIR/vendor/librime/ios}"
case "$RUST_TARGET" in
    aarch64-apple-ios) runtime_name="iphoneos-arm64" ;;
    aarch64-apple-ios-sim) runtime_name="iphonesimulator-arm64" ;;
    x86_64-apple-ios) runtime_name="iphonesimulator-x86_64" ;;
    *) runtime_name="$RUST_TARGET" ;;
esac

candidate="$runtime_root"
if [ -d "$runtime_root/$runtime_name" ]; then
    candidate="$runtime_root/$runtime_name"
elif [ -d "$runtime_root/$RUST_TARGET" ]; then
    candidate="$runtime_root/$RUST_TARGET"
fi

archive_has_lua_module() {
    local archive="$1"
    if command -v nm >/dev/null 2>&1; then
        local symbols
        symbols="$(nm "$archive" 2>/dev/null || true)"
        if grep -Eq 'rime_lua_initialize|rime_lua_finalize|LuaProcessor|LuaTranslator' <<<"$symbols"; then
            return 0
        fi
    fi
    if command -v strings >/dev/null 2>&1; then
        local raw_strings
        raw_strings="$(strings "$archive" 2>/dev/null || true)"
        if grep -q 'lua_processor' <<<"$raw_strings" &&
            grep -q 'lua_translator' <<<"$raw_strings"; then
            return 0
        fi
    fi
    return 1
}

if [ -f "$candidate/include/rime_api.h" ] && [ -f "$candidate/lib/librime.a" ]; then
    if ! archive_has_lua_module "$candidate/lib/librime.a"; then
        echo "ERROR: iOS librime runtime is missing the merged librime-lua module: $candidate/lib/librime.a" >&2
        echo "Rebuild it with: scripts/build-ios-librime.sh --target $RUST_TARGET" >&2
        exit 1
    fi
    echo "Checking Rust iOS FFI target with librime runtime: $candidate"
    KEYTAO_IOS_RIME_ROOT="$candidate" \
    RIME_LIB_DIR="$candidate/lib" \
    SDKROOT="$SDKROOT" \
    cargo check -p keytao-core-ffi --target "$RUST_TARGET"
else
    echo "Skipping Rust iOS link check: no iOS librime runtime at $candidate"
    echo "Expected include/rime_api.h and lib/librime.a."
    echo "Import one with: scripts/ios-librime-runtime.sh import-sdk --target $RUST_TARGET --source /path/to/ios-librime-sdk"
fi

echo "iOS IME source checks passed"
