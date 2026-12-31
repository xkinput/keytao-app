#!/usr/bin/env bash
set -euo pipefail
export COPYFILE_DISABLE=1

REPO_DIR="$(cd "${SRCROOT:?}/../.." && pwd)"
RESOURCES_DIR="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
case "${PLATFORM_NAME:?}" in
    iphoneos) runtime="iphoneos-arm64" ;;
    iphonesimulator)
        case " ${ARCHS:?} " in
            *" arm64 "*) runtime="iphonesimulator-arm64" ;;
            *" x86_64 "*) runtime="iphonesimulator-x86_64" ;;
            *) echo "error: Unsupported simulator architectures: $ARCHS" >&2; exit 1 ;;
        esac
        ;;
    *) echo "error: Unsupported iOS platform: $PLATFORM_NAME" >&2; exit 1 ;;
esac

# The staged runtime includes the same optional schema overlay as the old iOS app.
RIME_DATA_DIR="$REPO_DIR/target/keytao-ios-runtime/$runtime/rime-data"
if [ ! -f "$RIME_DATA_DIR/default.yaml" ]; then
    RIME_DATA_DIR="$REPO_DIR/vendor/librime/ios/$runtime/rime-data"
fi
CONFIG_DIR="$REPO_DIR/crates/keytao-ios-ime/Sources/KeyTaoIOSIME/Resources"
KEYBOARD_YAML="$REPO_DIR/crates/keytao-theme/default-keyboard.yaml"
KEYBOARD_RESOURCES_DIR="$REPO_DIR/crates/keytao-theme/resources"
core_version="$(awk '
    /^\[package\]$/ { package_section = 1; next }
    /^\[/ { package_section = 0 }
    package_section && /^version[[:space:]]*=/ {
        sub(/^[^=]*=[[:space:]]*"/, ""); sub(/".*/, ""); print; exit
    }
    package_section && /^version\.workspace[[:space:]]*=[[:space:]]*true/ { print "workspace"; exit }
' "$REPO_DIR/crates/keytao-core/Cargo.toml")"
if [ "$core_version" = "workspace" ]; then
    core_version="$(awk '
        /^\[workspace\.package\]$/ { workspace_package = 1; next }
        /^\[/ { workspace_package = 0 }
        workspace_package && /^version[[:space:]]*=/ {
            sub(/^[^=]*=[[:space:]]*"/, ""); sub(/".*/, ""); print; exit
        }
    ' "$REPO_DIR/Cargo.toml")"
fi
if [ -z "$core_version" ]; then
    echo "error: Missing keytao-core package version" >&2
    exit 1
fi
required=("$RIME_DATA_DIR/default.yaml")
if [ "${PRODUCT_NAME:?}" = "KeyTaoKeyboard" ]; then
    required+=("$CONFIG_DIR/keytao_ios_ime.json" "$CONFIG_DIR/keytao-logo.png" "$CONFIG_DIR/keytao_icons.ttf")
    required+=("$KEYBOARD_RESOURCES_DIR/emoji-keywords-zh.json" "$KEYBOARD_RESOURCES_DIR/LICENSE-UNICODE.txt")
else
    required+=(
        "$KEYBOARD_YAML"
        "$CONFIG_DIR/keytao_icons.ttf"
        "$REPO_DIR/flutter_app/assets/licenses/ggml-LICENSE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/sensevoice-LICENSE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/sensevoice-model-NOTICE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/tinyasr-LICENSE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/tinyasr-LICENSE-EXCEPTION.txt"
        "$REPO_DIR/flutter_app/assets/licenses/ppocrv6-NOTICE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/ppocrv6-LICENSE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/rten-LICENSE.txt"
        "$REPO_DIR/flutter_app/assets/licenses/unicode-LICENSE.txt"
    )
fi
for source in "${required[@]}"; do
    if [ ! -f "$source" ]; then
        echo "error: Missing iOS bundle input: $source" >&2
        exit 1
    fi
done

mkdir -p "$RESOURCES_DIR"
cp "$REPO_DIR/flutter_app/assets/licenses/chinese-ime-lm-"{LICENSE,NOTICE}.txt "$RESOURCES_DIR/"
LIBJD_ENGINE_DIR="$REPO_DIR/target/keytao-ios-libjd"
if [[ "$runtime" == iphoneos-arm64 && -f "$LIBJD_ENGINE_DIR/libjd-engine.a" ]]; then
    cp "$LIBJD_ENGINE_DIR/libjd-engine-LICENSE.txt" "$LIBJD_ENGINE_DIR/libjd-engine-SOURCE.txt" "$RESOURCES_DIR/"
fi
rm -rf "$RESOURCES_DIR/rime-data" "$RESOURCES_DIR/addon-schemas"
ditto "$RIME_DATA_DIR" "$RESOURCES_DIR/rime-data"
printf '%s' "$core_version" > "$RESOURCES_DIR/keytao-core-version"
if [ "$PRODUCT_NAME" = "KeyTaoKeyboard" ]; then
    cp "$CONFIG_DIR/keytao_ios_ime.json" "$CONFIG_DIR/keytao-logo.png" "$CONFIG_DIR/keytao_icons.ttf" "$RESOURCES_DIR/"
    cp "$KEYBOARD_RESOURCES_DIR/emoji-keywords-zh.json" "$KEYBOARD_RESOURCES_DIR/LICENSE-UNICODE.txt" "$RESOURCES_DIR/"
    if [ -f "$KEYBOARD_RESOURCES_DIR/symbol-keywords.json" ]; then
        cp "$KEYBOARD_RESOURCES_DIR/symbol-keywords.json" "$RESOURCES_DIR/"
    fi
else
    cp "$KEYBOARD_YAML" "$RESOURCES_DIR/default-keyboard.yaml"
    cp "$CONFIG_DIR/keytao_icons.ttf" "$RESOURCES_DIR/"
    cp "$REPO_DIR/flutter_app/assets/licenses/ggml-LICENSE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/sensevoice-LICENSE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/sensevoice-model-NOTICE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/tinyasr-LICENSE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/tinyasr-LICENSE-EXCEPTION.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/ppocrv6-NOTICE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/ppocrv6-LICENSE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/rten-LICENSE.txt" \
       "$REPO_DIR/flutter_app/assets/licenses/unicode-LICENSE.txt" \
       "$RESOURCES_DIR/"
fi
