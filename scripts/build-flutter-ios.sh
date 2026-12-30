#!/usr/bin/env bash
# Build the Flutter containing app and keyboard, then package an IPA for re-signing.
set -euo pipefail
export COPYFILE_DISABLE=1

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLUTTER_BIN="${FLUTTER_BIN:-flutter}"
OUTPUT_DIR="$PROJECT_DIR/flutter_app/build/ios/ipa"
PUBSPEC_VERSION="$(awk '/^version:/ {print $2; exit}' "$PROJECT_DIR/flutter_app/pubspec.yaml")"
VERSION="${PUBSPEC_VERSION%%+*}"
BUILD_NUMBER="${PUBSPEC_VERSION##*+}"
BUILD_FFI=true
BUILD_SPEECH="auto"
BILLING_CHANNEL="direct"

usage() {
    cat <<EOF
Usage: $0 [--version VERSION] [--build-number NUMBER] [--output-dir DIR] [--billing-channel direct|app_store] [--skip-ffi] [--skip-speech|--rebuild-speech]

Builds iOS release with --no-codesign and packages it with ad-hoc App Group
entitlements for re-signing (no developer certificate or provisioning profile):
  keytao-app-<version>-ios-arm64-unsigned.ipa

Requires Flutter, Xcode, the aarch64-apple-ios Rust target and an imported
vendor/librime/ios/iphoneos-arm64 runtime. No librime download is performed.
Set FLUTTER_BIN to an SDK's flutter executable if it is not on PATH.
--skip-ffi reuses target/keytao-ios-runtime/iphoneos-arm64 prepared earlier.
--skip-speech reuses target/keytao-ios-speech/iphoneos-arm64 without building it.
--rebuild-speech forces rebuilding target/keytao-ios-speech/iphoneos-arm64.
EOF
}

die() { echo "ERROR: $*" >&2; exit 1; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --version) VERSION="${2:?--version requires a value}"; shift 2 ;;
        --build-number) BUILD_NUMBER="${2:?--build-number requires a value}"; shift 2 ;;
        --output-dir) OUTPUT_DIR="${2:?--output-dir requires a value}"; shift 2 ;;
        --billing-channel) BILLING_CHANNEL="${2:?--billing-channel requires a value}"; shift 2 ;;
        --skip-ffi) BUILD_FFI=false; shift ;;
        --skip-speech) BUILD_SPEECH="skip"; shift ;;
        --rebuild-speech) BUILD_SPEECH="force"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.-]+)?$ ]] || die "invalid version: $VERSION"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || die "build number must be numeric"
[[ "$BILLING_CHANNEL" == "direct" || "$BILLING_CHANNEL" == "app_store" ]] || \
    die "invalid billing channel: $BILLING_CHANNEL (expected direct or app_store)"
command -v "$FLUTTER_BIN" >/dev/null || die "Flutter not found: $FLUTTER_BIN"

RIME_LIB="$PROJECT_DIR/vendor/librime/ios/iphoneos-arm64/lib"
REBUILD_RIME="scripts/build-ios-librime.sh --target aarch64-apple-ios"
[[ -s "$RIME_LIB/libchinese_ime_lm_ffi.a" && -s "$RIME_LIB/librime.a" ]] ||
    die "iOS librime is missing model support; rebuild with $REBUILD_RIME"
rime_symbols="$(xcrun nm -jU "$RIME_LIB/librime.a")"
grep -Fxq '__Z28rime_require_module_octagramv' <<<"$rime_symbols" ||
    die "iOS librime is missing Octagram; rebuild with $REBUILD_RIME"

if [ "$BUILD_FFI" = true ]; then
    "$PROJECT_DIR/scripts/build-ios-ffi.sh" --target aarch64-apple-ios --release
fi
test -f "$PROJECT_DIR/target/keytao-ios-runtime/iphoneos-arm64/lib/libkeytao_core_ffi.a" || \
    die "missing staged keyboard FFI; run scripts/build-ios-ffi.sh --target aarch64-apple-ios --release"
test -f "$PROJECT_DIR/target/keytao-ios-libjd/libjd-engine.a" || \
    die "missing staged libjd-engine; run scripts/build-ios-ffi.sh --target aarch64-apple-ios --release"

SPEECH_LIB="$PROJECT_DIR/target/keytao-ios-speech/iphoneos-arm64/lib/libkeytao_speech.a"
if [ "$BUILD_SPEECH" = "force" ] || { [ "$BUILD_SPEECH" = "auto" ] && [ ! -f "$SPEECH_LIB" ]; }; then
    "$PROJECT_DIR/scripts/build-ios-speech.sh" --target aarch64-apple-ios --release
elif [ -f "$SPEECH_LIB" ]; then
    echo "==> Reusing staged iOS speech library: $SPEECH_LIB"
fi
test -f "$SPEECH_LIB" || \
    die "missing staged iOS speech library; run scripts/build-ios-speech.sh --target aarch64-apple-ios --release"

(
    cd "$PROJECT_DIR/flutter_app"
    "$FLUTTER_BIN" build ios --release --no-codesign \
        --build-name "${VERSION%%-*}" --build-number "$BUILD_NUMBER" \
        "--dart-define=KEYTAO_VERSION=$VERSION" \
        "--dart-define=KEYTAO_BILLING_CHANNEL=$BILLING_CHANNEL"
)

APP="$PROJECT_DIR/flutter_app/build/ios/iphoneos/KeyTao.app"
KEYBOARD="$APP/PlugIns/KeyTaoKeyboard.appex"
for required in \
    "$APP/KeyTao" "$APP/Info.plist" "$KEYBOARD/KeyTaoKeyboard" "$KEYBOARD/Info.plist" \
    "$APP/rime-data/default.yaml" "$KEYBOARD/rime-data/default.yaml"; do
    test -f "$required" || die "missing IPA input: $required"
done
test -x "$APP/KeyTao" && test -x "$KEYBOARD/KeyTaoKeyboard" || die "missing executable permissions"
# Older Swift compilers can omit the keyboard's native Liquid Glass code.
keyboard_symbols="$(xcrun nm -ju "$KEYBOARD/KeyTaoKeyboard")"
for glass_class in UIGlassEffect UIGlassContainerEffect; do
    grep -Fxq "_OBJC_CLASS_\$_$glass_class" <<<"$keyboard_symbols" || \
        die "KeyTaoKeyboard is missing $glass_class. Build with Xcode 26 or newer."
done
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Info.plist"; }
[ "$(plist_value "$APP" CFBundleIdentifier)" = "ink.rea.keytao-app" ] || die "wrong app identifier"
[ "$(plist_value "$KEYBOARD" CFBundleIdentifier)" = "ink.rea.keytao-app.keyboard" ] || die "wrong keyboard identifier"
for bundle in "$APP" "$KEYBOARD"; do
    [ "$(plist_value "$bundle" CFBundleShortVersionString)" = "${VERSION%%-*}" ] || die "wrong bundle version"
    [ "$(plist_value "$bundle" CFBundleVersion)" = "$BUILD_NUMBER" ] || die "wrong build number"
    [[ -s "$bundle/libjd-engine-LICENSE.txt" && -s "$bundle/libjd-engine-SOURCE.txt" ]] || \
        die "missing libjd-engine notices: $bundle"
    [[ ! -e "$bundle/embedded.mobileprovision" ]] || die "unexpected provisioning profile: $bundle"
    if codesign -d "$bundle" >/dev/null 2>&1; then
        die "expected unsigned bundle: $bundle"
    fi
done
for executable in "$KEYBOARD/KeyTaoKeyboard" "$APP/Frameworks/keytao_app_bridge.framework/keytao_app_bridge"; do
    # Rust's release cdylib can strip the private C symbols. This string is
    # present only in the static loader, whose direct calls require libjd.
    strings="$(strings "$executable")"
    grep -Fq 'unrecognized bundled iOS libjd ABI' <<<"$strings" || \
        die "libjd-engine is not linked in $executable"
    grep -Fq 'ime_lm: cannot open model file' <<<"$strings" ||
        die "Rime candidate filter is not linked in $executable"
    grep -Fq "registering components from module 'grammar'." <<<"$strings" ||
        die "Octagram is not linked in $executable"
done

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/keytao-flutter-ios.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/Payload"
TEMPLATE_APP="$WORK_DIR/Payload/KeyTao.app"
ditto "$APP" "$TEMPLATE_APP"
python3 "$PROJECT_DIR/scripts/prune-unused-flutter-fonts.py" \
    "$TEMPLATE_APP/Frameworks/App.framework/flutter_assets"
# Sideloaders read requested App Groups from the binaries' entitlements.
codesign --sign - --generate-entitlement-der \
    --entitlements "$PROJECT_DIR/flutter_app/ios/KeyTaoKeyboard/KeyTaoKeyboard.entitlements" \
    "$TEMPLATE_APP/PlugIns/KeyTaoKeyboard.appex"
codesign --sign - --generate-entitlement-der \
    --entitlements "$PROJECT_DIR/flutter_app/ios/Runner/Runner.entitlements" "$TEMPLATE_APP"
codesign --verify --deep --strict "$TEMPLATE_APP"
IPA_NAME="keytao-app-${VERSION}-ios-arm64-unsigned.ipa"
(
    cd "$WORK_DIR"
    zip -qry "$IPA_NAME" Payload
)
unzip -t "$WORK_DIR/$IPA_NAME" > "$WORK_DIR/zip-check.txt"
unzip -Z1 "$WORK_DIR/$IPA_NAME" > "$WORK_DIR/manifest.txt"
for entry in \
    Payload/KeyTao.app/KeyTao \
    Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex/KeyTaoKeyboard \
    Payload/KeyTao.app/keytao_icons.ttf \
    Payload/KeyTao.app/ggml-LICENSE.txt \
    Payload/KeyTao.app/sensevoice-LICENSE.txt \
    Payload/KeyTao.app/sensevoice-model-NOTICE.txt \
    Payload/KeyTao.app/Frameworks/App.framework/flutter_assets/assets/licenses/ggml-LICENSE.txt \
    Payload/KeyTao.app/Frameworks/App.framework/flutter_assets/assets/licenses/sensevoice-LICENSE.txt \
    Payload/KeyTao.app/Frameworks/App.framework/flutter_assets/assets/licenses/sensevoice-model-NOTICE.txt; do
    grep -Fx "$entry" "$WORK_DIR/manifest.txt" >/dev/null || die "missing IPA entry: $entry"
done

# Verify finished IPA contents: speech symbol only in main App, Info.plist voice keys, and notices.
VERIFY_DIR="$WORK_DIR/ipa-verify"
mkdir -p "$VERIFY_DIR"
unzip -q "$WORK_DIR/$IPA_NAME" \
    Payload/KeyTao.app/KeyTao \
    Payload/KeyTao.app/Info.plist \
    Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex/KeyTaoKeyboard \
    Payload/KeyTao.app/ggml-LICENSE.txt \
    Payload/KeyTao.app/sensevoice-LICENSE.txt \
    Payload/KeyTao.app/sensevoice-model-NOTICE.txt \
    -d "$VERIFY_DIR"

app_speech_symbols="$(xcrun nm -jU "$VERIFY_DIR/Payload/KeyTao.app/KeyTao" 2>/dev/null || true)"
grep -Fxq '_keytao_speech_open' <<<"$app_speech_symbols" || \
    die "KeyTao.app binary in finished IPA is missing _keytao_speech_open"
kb_speech_symbols="$(xcrun nm -jU "$VERIFY_DIR/Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex/KeyTaoKeyboard" 2>/dev/null || true)"
# keytao_speech_installed_model_json is core's model lookup, not the recognizer.
if grep -Fxq '_keytao_speech_open' <<<"$kb_speech_symbols" || \
   strings "$VERIFY_DIR/Payload/KeyTao.app/PlugIns/KeyTaoKeyboard.appex/KeyTaoKeyboard" | grep -Fq 'keytao_speech_open'; then
    die "KeyTaoKeyboard.appex must never link libkeytao_speech.a"
fi
[ "$(plist_value "$VERIFY_DIR/Payload/KeyTao.app" NSMicrophoneUsageDescription)" = "用于语音输入，声音只在本机识别" ] || \
    die "wrong or missing NSMicrophoneUsageDescription in IPA Info.plist"
plist_value "$VERIFY_DIR/Payload/KeyTao.app" UIBackgroundModes | grep -Fq 'audio' || \
    die "UIBackgroundModes in IPA Info.plist must include audio"
grep -Fq 'The ggml authors' "$VERIFY_DIR/Payload/KeyTao.app/ggml-LICENSE.txt" || \
    die "ggml license missing in IPA"
grep -Fq 'Mozilla Foundation' "$VERIFY_DIR/Payload/KeyTao.app/ggml-LICENSE.txt" || \
    die "llamafile notice missing in IPA ggml-LICENSE.txt"
grep -Fq 'llamafile' "$VERIFY_DIR/Payload/KeyTao.app/ggml-LICENSE.txt" || \
    die "llamafile reference missing in IPA ggml-LICENSE.txt"
grep -Fq 'FunASR' "$VERIFY_DIR/Payload/KeyTao.app/sensevoice-LICENSE.txt" || \
    die "SenseVoice license missing in IPA"
grep -Fq 'SenseVoiceSmall' "$VERIFY_DIR/Payload/KeyTao.app/sensevoice-model-NOTICE.txt" || \
    die "SenseVoice model notice missing in IPA"

mv "$WORK_DIR/$IPA_NAME" "$OUTPUT_DIR/$IPA_NAME"
echo "Created IPA for re-signing: $OUTPUT_DIR/$IPA_NAME"
