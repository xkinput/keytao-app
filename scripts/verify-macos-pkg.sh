#!/usr/bin/env bash
# Verify the macOS release pkg without installing it.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKSPACE_VERSION="$(awk '
    /^\[workspace\.package\]/ { section = 1; next }
    /^\[/ { section = 0 }
    section && /^version[[:space:]]*=/ { gsub(/["]/, "", $3); print $3; exit }
' "$PROJECT_DIR/Cargo.toml")"
PKG_PATH="${1:-$PROJECT_DIR/target/keytao-macos-pkg/keytao-app-${WORKSPACE_VERSION}-macos.pkg}"
PACKAGE_ARCH="${2:-universal}"
case "$PACKAGE_ARCH" in
    universal|arm64|x86_64) ;;
    *) echo "ERROR: unknown package architecture: $PACKAGE_ARCH" >&2; exit 2 ;;
esac

require_command() {
    local command_name="$1"
    if ! command -v "$command_name" >/dev/null 2>&1; then
        echo "ERROR: required command not found: $command_name" >&2
        exit 1
    fi
}

require_file() {
    local path="$1"
    if [ ! -f "$path" ]; then
        echo "ERROR: missing file: $path" >&2
        exit 1
    fi
}

require_dir() {
    local path="$1"
    if [ ! -d "$path" ]; then
        echo "ERROR: missing directory: $path" >&2
        exit 1
    fi
}

require_glob() {
    local pattern="$1"
    if ! compgen -G "$pattern" >/dev/null; then
        echo "ERROR: missing match: $pattern" >&2
        exit 1
    fi
}

payload_contains() {
    local payload="$1"
    local path="$2"
    if ! grep -Fxq -- "$path" <<<"$payload"; then
        echo "ERROR: pkg payload is missing $path" >&2
        exit 1
    fi
}

plist_value() {
    local plist="$1"
    local key="$2"
    plutil -extract "$key" raw -o - "$plist"
}

require_architectures() {
    local binary="$1"
    local architectures
    require_file "$binary"
    architectures="$(lipo -archs "$binary")"
    echo "Architectures ($binary): $architectures"
    case "$PACKAGE_ARCH:$architectures" in
        'universal:x86_64 arm64'|'universal:arm64 x86_64'|arm64:arm64|x86_64:x86_64) ;;
        *)
            echo "ERROR: expected $PACKAGE_ARCH architecture(s): $binary" >&2
            exit 1
            ;;
    esac
}

check_external_links() {
    local bundle="$1"
    local label="$2"
    local log="$3"

    : > "$log"
    while IFS= read -r file; do
        if file "$file" | grep -q 'Mach-O'; then
            echo "==> otool -L $file" >> "$log"
            otool -L "$file" >> "$log"
        fi
    done < <(find "$bundle/Contents/MacOS" "$bundle/Contents/Frameworks" -type f -print)

    if grep -E '/opt/homebrew|/usr/local|/nix/store' "$log"; then
        echo "ERROR: $label references package-manager libraries" >&2
        exit 1
    fi
}

if [ "$(uname -s)" != "Darwin" ]; then
    echo "ERROR: macOS pkg verification must run on macOS." >&2
    exit 1
fi

require_command pkgutil
require_command plutil
require_command otool
require_command codesign
require_command cpio
require_command gzip
require_command file
require_command lipo
require_command xcrun

if [ ! -f "$PKG_PATH" ]; then
    echo "ERROR: missing pkg: $PKG_PATH" >&2
    exit 1
fi

PKG_PATH="$(cd "$(dirname "$PKG_PATH")" && pwd)/$(basename "$PKG_PATH")"
echo "==> Verifying macOS pkg: $PKG_PATH"
ls -lh "$PKG_PATH"

PAYLOAD_FILES="$(pkgutil --payload-files "$PKG_PATH")"
payload_contains "$PAYLOAD_FILES" "./Applications/KeyTao.app"
payload_contains "$PAYLOAD_FILES" "./Applications/KeyTao.app/Contents/MacOS/KeyTao"
payload_contains "$PAYLOAD_FILES" "./Applications/KeyTao.app/Contents/Resources/rime-data/default.yaml"
payload_contains "$PAYLOAD_FILES" "./Applications/KeyTao.app/Contents/Frameworks/rime-plugins/librime-lua.dylib"
payload_contains "$PAYLOAD_FILES" "./Library/Input Methods/KeyTao.app"
payload_contains "$PAYLOAD_FILES" "./Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME"
payload_contains "$PAYLOAD_FILES" "./Library/Input Methods/KeyTao.app/Contents/MacOS/keytao-voice"
payload_contains "$PAYLOAD_FILES" "./Library/Input Methods/KeyTao.app/Contents/Resources/default-theme.yaml"
payload_contains "$PAYLOAD_FILES" "./Library/Input Methods/KeyTao.app/Contents/Frameworks/rime-plugins/librime-lua.dylib"
if grep -Eq '^\./Library/Input Methods/KeyTao\.app/Contents/Resources/rime-data(/|$)' <<<"$PAYLOAD_FILES"; then
    echo "ERROR: rime-data must only be packaged in the main app bundle." >&2
    exit 1
fi

if grep -E '(^|/)\._|/\.__' <<<"$PAYLOAD_FILES" >/dev/null; then
    echo "WARNING: pkg payload contains AppleDouble metadata entries." >&2
fi

TMP_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

EXPANDED="$TMP_DIR/pkg"
ROOT="$TMP_DIR/root"
pkgutil --expand "$PKG_PATH" "$EXPANDED"
mkdir -p "$ROOT"
(cd "$ROOT" && gzip -dc "$EXPANDED/Payload" | cpio -idm --quiet)

MAIN_APP="$ROOT/Applications/KeyTao.app"
IME_APP="$ROOT/Library/Input Methods/KeyTao.app"
POSTINSTALL="$EXPANDED/Scripts/postinstall"
PACKAGE_INFO="$EXPANDED/PackageInfo"

require_dir "$MAIN_APP"
require_dir "$IME_APP"
require_file "$POSTINSTALL"
if [[ "$PACKAGE_ARCH" == arm64 ]]; then
    require_file "$EXPANDED/Scripts/preinstall"
elif [[ -e "$EXPANDED/Scripts/preinstall" ]]; then
    echo "ERROR: unexpected preinstall script for $PACKAGE_ARCH package." >&2
    exit 1
fi
require_file "$PACKAGE_INFO"
require_file "$MAIN_APP/Contents/MacOS/KeyTao"
require_file "$MAIN_APP/Contents/Info.plist"
require_file "$MAIN_APP/Contents/Resources/rime-data/default.yaml"
require_glob "$MAIN_APP/Contents/Frameworks/librime*.dylib"
require_file "$MAIN_APP/Contents/Frameworks/rime-plugins/librime-lua.dylib"
require_file "$MAIN_APP/Contents/Frameworks/rime-plugins/librime-ime-lm.dylib"
require_file "$IME_APP/Contents/MacOS/KeyTaoIME"
require_file "$IME_APP/Contents/MacOS/keytao-voice"
require_file "$IME_APP/Contents/Info.plist"
require_file "$IME_APP/Contents/Resources/default-theme.yaml"
require_glob "$IME_APP/Contents/Frameworks/librime*.dylib"
require_file "$IME_APP/Contents/Frameworks/libkeytao_core_ffi.dylib"
require_file "$IME_APP/Contents/Frameworks/rime-plugins/librime-lua.dylib"
require_file "$IME_APP/Contents/Frameworks/rime-plugins/librime-ime-lm.dylib"

require_architectures "$MAIN_APP/Contents/MacOS/KeyTao"
require_architectures "$MAIN_APP/Contents/Frameworks/keytao_app_bridge.framework/keytao_app_bridge"
IME_BINARY="$IME_APP/Contents/MacOS/KeyTaoIME"
require_architectures "$IME_BINARY"
VOICE_HELPER="$IME_APP/Contents/MacOS/keytao-voice"
require_architectures "$VOICE_HELPER"
# An older Swift compiler can silently omit the native Liquid Glass code.
for arch in $(lipo -archs "$IME_BINARY"); do
    if ! xcrun nm -arch "$arch" -ju "$IME_BINARY" | grep -Fx '_OBJC_CLASS_$_NSGlassEffectView' >/dev/null; then
        echo "ERROR: KeyTaoIME ($arch) is missing native Liquid Glass. Build with Xcode 26 or newer." >&2
        exit 1
    fi
done
require_architectures "$IME_APP/Contents/Frameworks/libkeytao_core_ffi.dylib"
for bundle in "$MAIN_APP" "$IME_APP"; do
    require_file "$bundle/Contents/Frameworks/rime-plugins/librime-octagram.dylib"
    ime_lm_rime="$(otool -L "$bundle/Contents/Frameworks/rime-plugins/librime-ime-lm.dylib" |
        awk '/^[[:space:]]+@rpath\/librime\./ {print $1; exit}')"
    require_file "$bundle/Contents/Frameworks/${ime_lm_rime#@rpath/}"
    require_file "$bundle/Contents/Resources/chinese-ime-lm-LICENSE.txt"
    require_file "$bundle/Contents/Resources/chinese-ime-lm-NOTICE.txt"
    require_architectures "$bundle/Contents/Frameworks/libjd-engine.dylib"
    require_file "$bundle/Contents/Resources/libjd-engine-LICENSE.txt"
    require_file "$bundle/Contents/Resources/libjd-engine-SOURCE.txt"
    for dylib in "$bundle/Contents/Frameworks/"librime*.dylib; do
        require_architectures "$dylib"
    done
    while IFS= read -r -d '' binary; do
        case "$(file -b "$binary")" in
            Mach-O*) require_architectures "$binary" ;;
        esac
    done < <(find "$bundle" -type f -print0)
done

MAIN_BUNDLE_ID="$(plist_value "$MAIN_APP/Contents/Info.plist" CFBundleIdentifier)"
IME_BUNDLE_ID="$(plist_value "$IME_APP/Contents/Info.plist" CFBundleIdentifier)"
if [ "$MAIN_BUNDLE_ID" != "ink.rea.keytao-app" ]; then
    echo "ERROR: unexpected main app bundle id: $MAIN_BUNDLE_ID" >&2
    exit 1
fi
if [ "$IME_BUNDLE_ID" != "ink.rea.inputmethod.keytao" ]; then
    echo "ERROR: unexpected IME bundle id: $IME_BUNDLE_ID" >&2
    exit 1
fi
if [[ "$(plist_value "$IME_APP/Contents/Info.plist" InputMethodConnectionName)" != "${IME_BUNDLE_ID}_Connection" ]]; then
    echo "ERROR: the IMKit connection name must match the IME bundle identifier" >&2
    exit 1
fi
for usage_key in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
    usage_value="$(plist_value "$IME_APP/Contents/Info.plist" "$usage_key" 2>/dev/null || true)"
    if [ -z "$usage_value" ]; then
        echo "ERROR: IME Info.plist is missing $usage_key" >&2
        exit 1
    fi
done

PKG_VERSION="$(sed -n 's/.*<pkg-info[^>]*[[:space:]]version="\([^"]*\)".*/\1/p' "$PACKAGE_INFO" | head -1)"
echo "pkg version: $PKG_VERSION"
EXPECTED_BUNDLE_VERSION="$(printf '%s' "$PKG_VERSION" | sed -E 's/[^0-9.]+/./g; s/\.+/./g; s/^\.//; s/\.$//')"
for bundle in "$MAIN_APP" "$IME_APP"; do
    APP_VERSION="$(plist_value "$bundle/Contents/Info.plist" CFBundleShortVersionString)"
    BUNDLE_VERSION="$(plist_value "$bundle/Contents/Info.plist" CFBundleVersion)"
    echo "Bundle version ($bundle): $APP_VERSION ($BUNDLE_VERSION)"
    if [ "$APP_VERSION" != "$PKG_VERSION" ] || [ "$BUNDLE_VERSION" != "$EXPECTED_BUNDLE_VERSION" ]; then
        echo "ERROR: bundle version does not match pkg version $PKG_VERSION: $bundle" >&2
        exit 1
    fi
done

# cfprefsd owns preference writes for every process on the machine; an installer
# has no business terminating it.
if grep -Fq 'killall cfprefsd' "$POSTINSTALL"; then
    echo "ERROR: postinstall must not kill the system preferences daemon" >&2
    exit 1
fi

grep -Fq '"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --register-input-source' "$POSTINSTALL"
grep -Fq '"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --disable-legacy-input-sources' "$POSTINSTALL"
grep -Fq '"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --enable-input-source' "$POSTINSTALL"
grep -Fq '"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --select-input-source' "$POSTINSTALL"
if grep -Eq 'postinstall-action="(logout|restart|shutdown)"' "$PACKAGE_INFO"; then
    echo "ERROR: the macOS installer must not require logout or restart" >&2
    exit 1
fi

check_external_links "$MAIN_APP" "main app" "$TMP_DIR/main-otool.txt"
check_external_links "$IME_APP" "IME app" "$TMP_DIR/ime-otool.txt"

HELPER_FOREIGN_DEPS="$(otool -L "$VOICE_HELPER" | awk '/^[[:space:]]/ { print $1 }' | grep -Ev '^(/usr/lib/|/System/)' || true)"
if [ -n "$HELPER_FOREIGN_DEPS" ]; then
    echo "ERROR: keytao-voice links against non-system libraries:" >&2
    echo "$HELPER_FOREIGN_DEPS" >&2
    exit 1
fi

codesign --verify --deep --strict --verbose=2 "$MAIN_APP"
codesign --verify --deep --strict --verbose=2 "$IME_APP"
codesign --verify --strict --verbose=2 "$VOICE_HELPER"

HELPER_SIGN_INFO="$(codesign -dv "$VOICE_HELPER" 2>&1 || true)"
if ! grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*\bruntime\b' <<<"$HELPER_SIGN_INFO"; then
    echo "ERROR: keytao-voice helper must be signed with hardened runtime (--options runtime)" >&2
    exit 1
fi

IME_ENTITLEMENTS="$(codesign -d --entitlements :- "$IME_APP" 2>/dev/null || true)"
if ! python3 -c '
import plistlib, sys
raw = sys.stdin.buffer.read().strip()
if not raw:
    sys.exit(1)
try:
    ent = plistlib.loads(raw)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(ent, dict) and ent.get("com.apple.security.device.audio-input") is True else 1)
' <<<"$IME_ENTITLEMENTS"; then
    echo "ERROR: IME app must carry com.apple.security.device.audio-input = true entitlement" >&2
    exit 1
fi

HELPER_ENTITLEMENTS="$(codesign -d --entitlements :- "$VOICE_HELPER" 2>/dev/null || true)"
if ! python3 -c '
import plistlib, sys
raw = sys.stdin.buffer.read().strip()
if not raw:
    sys.exit(0)
try:
    ent = plistlib.loads(raw)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(ent, dict) and len(ent) == 0 else 1)
' <<<"$HELPER_ENTITLEMENTS"; then
    echo "ERROR: keytao-voice helper must not carry any entitlements" >&2
    exit 1
fi

if [ -n "${KEYTAO_INSTALLER_IDENTITY:-}" ]; then
    echo "==> Verifying Developer ID signatures across all Mach-O files and pkg..."
    dev_id_failures=0
    expected_team_id=""
    macho_count=0

    for bundle in "$MAIN_APP" "$IME_APP"; do
        while IFS= read -r -d '' binary; do
            case "$(file -b "$binary")" in
                Mach-O*) ;;
                *) continue ;;
            esac
            macho_count=$((macho_count + 1))
            if ! sign_info="$(codesign -dv --verbose=4 "$binary" 2>&1)"; then
                echo "ERROR: failed to read code signature for $binary:" >&2
                printf '%s\n' "$sign_info" >&2
                dev_id_failures=$((dev_id_failures + 1))
                continue
            fi
            binary_failed=0
            if ! grep -Eq '^CodeDirectory .*flags=0x[0-9a-fA-F]+\([^)]*\bruntime\b' <<<"$sign_info"; then
                echo "ERROR: Mach-O binary is missing hardened runtime flag: $binary" >&2
                dev_id_failures=$((dev_id_failures + 1))
                binary_failed=1
            fi
            if ! grep -Eq '^Authority=Developer ID Application:' <<<"$sign_info"; then
                echo "ERROR: Mach-O binary is not signed with a Developer ID Application authority: $binary" >&2
                dev_id_failures=$((dev_id_failures + 1))
                binary_failed=1
            fi
            timestamp_val="$(awk '/^Timestamp=/ { sub(/^[^=]*=/, ""); print; exit }' <<<"$sign_info")"
            if [ -z "$timestamp_val" ] || [ "$timestamp_val" = "none" ]; then
                echo "ERROR: Mach-O binary is missing a secure timestamp: $binary" >&2
                dev_id_failures=$((dev_id_failures + 1))
                binary_failed=1
            fi
            team_id="$(awk '/^TeamIdentifier=/ { sub(/^[^=]*=/, ""); print; exit }' <<<"$sign_info")"
            if [ -z "$team_id" ] || [ "$team_id" = "not set" ]; then
                echo "ERROR: Mach-O binary has no TeamIdentifier: $binary" >&2
                dev_id_failures=$((dev_id_failures + 1))
                binary_failed=1
            elif [ -z "$expected_team_id" ]; then
                expected_team_id="$team_id"
            elif [ "$team_id" != "$expected_team_id" ]; then
                echo "ERROR: Mach-O binary TeamIdentifier mismatch ($team_id != $expected_team_id): $binary" >&2
                dev_id_failures=$((dev_id_failures + 1))
                binary_failed=1
            fi
            if [ "$binary_failed" -ne 0 ]; then
                printf '%s\n' "$sign_info" >&2
            fi
            bin_entitlements="$(codesign -d --entitlements - --xml "$binary" 2>/dev/null || true)"
            if ! python3 -c '
import plistlib, sys
raw = sys.stdin.buffer.read().strip()
if not raw:
    sys.exit(0)
try:
    ent = plistlib.loads(raw)
except Exception:
    sys.exit(1)
sys.exit(1 if isinstance(ent, dict) and "com.apple.security.get-task-allow" in ent else 0)
' <<<"$bin_entitlements"; then
                echo "ERROR: Mach-O binary carries com.apple.security.get-task-allow: $binary" >&2
                if [ -n "$bin_entitlements" ]; then
                    printf '%s\n' "$bin_entitlements" >&2
                fi
                dev_id_failures=$((dev_id_failures + 1))
            fi
        done < <(find "$bundle" -type f -print0)
    done

    if ! pkg_sig_output="$(pkgutil --check-signature "$PKG_PATH" 2>&1)"; then
        echo "ERROR: pkg signature check failed for $PKG_PATH:" >&2
        printf '%s\n' "$pkg_sig_output" >&2
        dev_id_failures=$((dev_id_failures + 1))
    else
        pkg_sig_failed=0
        if ! grep -Fq 'Status: signed by a developer certificate issued by Apple for distribution' <<<"$pkg_sig_output"; then
            echo "ERROR: pkg is not signed by an Apple distribution developer certificate" >&2
            dev_id_failures=$((dev_id_failures + 1))
            pkg_sig_failed=1
        fi
        if ! grep -Eq '^[[:space:]]*1\.[[:space:]]+Developer ID Installer:' <<<"$pkg_sig_output"; then
            echo "ERROR: pkg signing certificate is not a Developer ID Installer identity" >&2
            dev_id_failures=$((dev_id_failures + 1))
            pkg_sig_failed=1
        fi
        if ! grep -Fq 'Signed with a trusted timestamp on:' <<<"$pkg_sig_output"; then
            echo "ERROR: pkg signature is missing a trusted timestamp" >&2
            dev_id_failures=$((dev_id_failures + 1))
            pkg_sig_failed=1
        fi
        if [ "$pkg_sig_failed" -ne 0 ]; then
            printf '%s\n' "$pkg_sig_output" >&2
        fi
    fi

    if [ "$dev_id_failures" -ne 0 ]; then
        echo "ERROR: Developer ID pkg verification failed with $dev_id_failures issue(s)" >&2
        exit 1
    fi
    echo "    Verified $macho_count Mach-O files (TeamIdentifier=$expected_team_id) and Developer ID Installer pkg signature"
fi

echo "==> macOS pkg verification passed"
