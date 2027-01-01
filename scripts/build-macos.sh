#!/usr/bin/env bash
# Build a macOS pkg containing the main KeyTao app and the system IME bundle.
set -euo pipefail
export COPYFILE_DISABLE=1

PACKAGE_ARCHS=(universal)
case "${1:-}" in
    --all-archs) PACKAGE_ARCHS+=(arm64 x86_64); shift ;;
    --arch)
        if (( $# < 2 )); then
            echo "Usage: $0 [--all-archs | --arch universal|arm64|x86_64]" >&2
            exit 2
        fi
        case "$2" in
            universal|arm64|x86_64) PACKAGE_ARCHS=("$2"); shift 2 ;;
            *) echo "Unsupported macOS package architecture: $2" >&2; exit 2 ;;
        esac
        ;;
esac
if (( $# != 0 )); then
    echo "Usage: $0 [--all-archs | --arch universal|arm64|x86_64]" >&2
    exit 2
fi

RELEASE_SIGNING=0
CODESIGN_TIMESTAMP_ARGS=()
if [ -n "${KEYTAO_INSTALLER_IDENTITY:-}" ] ||
    [ -n "${KEYTAO_NOTARY_KEY_FILE:-}" ] ||
    [ -n "${KEYTAO_NOTARY_KEY_ID:-}" ] ||
    [ -n "${KEYTAO_NOTARY_ISSUER_ID:-}" ]; then
    missing_or_invalid=()
    if [ -z "${KEYTAO_CODESIGN_IDENTITY:-}" ] || [ "$KEYTAO_CODESIGN_IDENTITY" = "-" ]; then
        missing_or_invalid+=("KEYTAO_CODESIGN_IDENTITY")
    fi
    if [ -z "${KEYTAO_INSTALLER_IDENTITY:-}" ]; then
        missing_or_invalid+=("KEYTAO_INSTALLER_IDENTITY")
    fi
    if [ -z "${KEYTAO_NOTARY_KEY_FILE:-}" ]; then
        missing_or_invalid+=("KEYTAO_NOTARY_KEY_FILE")
    elif [ ! -f "$KEYTAO_NOTARY_KEY_FILE" ] || [ ! -r "$KEYTAO_NOTARY_KEY_FILE" ] || [ ! -s "$KEYTAO_NOTARY_KEY_FILE" ]; then
        missing_or_invalid+=("KEYTAO_NOTARY_KEY_FILE (must be a readable non-empty file: $KEYTAO_NOTARY_KEY_FILE)")
    fi
    if [ -z "${KEYTAO_NOTARY_KEY_ID:-}" ]; then
        missing_or_invalid+=("KEYTAO_NOTARY_KEY_ID")
    fi
    if [ -z "${KEYTAO_NOTARY_ISSUER_ID:-}" ]; then
        missing_or_invalid+=("KEYTAO_NOTARY_ISSUER_ID")
    fi
    if [ "${#missing_or_invalid[@]}" -gt 0 ]; then
        echo "ERROR: incomplete macOS Developer ID signing/notarization configuration:" >&2
        for item in "${missing_or_invalid[@]}"; do
            echo "  - $item" >&2
        done
        exit 1
    fi
    RELEASE_SIGNING=1
    CODESIGN_TIMESTAMP_ARGS=(--timestamp)
fi

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIBRIME_VERSION="${LIBRIME_VERSION:-$(source "$PROJECT_DIR/scripts/librime-versions.env"; printf '%s' "$LIBRIME_VERSION")}"
IME_BUILD_DIR="$PROJECT_DIR/target/keytao-macos-ime"
FLUTTER_DIR="$PROJECT_DIR/flutter_app"
MAIN_APP="$FLUTTER_DIR/build/macos/Build/Products/Release/KeyTao.app"
PKG_BUILD_DIR="$PROJECT_DIR/target/keytao-macos-pkg-build"
PKG_OUTPUT_DIR="$PROJECT_DIR/target/keytao-macos-pkg"
VENDOR_DIR="$PROJECT_DIR/vendor/librime/macos-universal"
VENDOR_ENV="$VENDOR_DIR/env.sh"
PACKAGE_VERSION="$(awk '
    /^\[workspace\.package\]/ { section = 1; next }
    /^\[/ { section = 0 }
    section && /^version[[:space:]]*=/ { gsub(/["]/, "", $3); print $3; exit }
' "$PROJECT_DIR/Cargo.toml")"
if [ -z "$PACKAGE_VERSION" ]; then
    echo "ERROR: workspace package version was not found." >&2
    exit 1
fi
# Match the IME's numeric Installer version (e.g. 1.2.1-alpha.89 -> 1.2.1.89).
BUNDLE_VERSION="$(printf '%s' "$PACKAGE_VERSION" | sed -E 's/[^0-9.]+/./g; s/\.+/./g; s/^\.//; s/\.$//')"

if { [ -z "${RIME_INCLUDE_DIR:-}" ] || [ -z "${RIME_LIB_DIR:-}" ]; } &&
    { [ ! -f "$VENDOR_ENV" ] ||
        [ ! -f "$VENDOR_DIR/include/rime_api.h" ] ||
        [ ! -e "$VENDOR_DIR/lib/librime.1.dylib" ] ||
        [ ! -f "$VENDOR_DIR/rime-data/default.yaml" ] ||
        [ "$LIBRIME_VERSION" = latest ] ||
        ! grep -Fqx "version=$LIBRIME_VERSION" "$VENDOR_DIR/librime-release.txt" 2>/dev/null; }; then
    "$PROJECT_DIR/scripts/fetch-librime.sh" \
        --platform macos \
        --version "$LIBRIME_VERSION" \
        --destination "$VENDOR_DIR"
fi

if [ -f "$VENDOR_ENV" ]; then
    # shellcheck disable=SC1090
    source "$VENDOR_ENV"
fi

find_rime_prefix() {
    for prefix in \
        "${RIME_PREFIX:-}" \
        "$VENDOR_DIR" \
        "/opt/homebrew/opt/librime" \
        "/usr/local/opt/librime" \
        "/run/current-system/sw"; do
        [ -n "$prefix" ] || continue
        if [ -f "$prefix/include/rime_api.h" ] && compgen -G "$prefix/lib/librime*.dylib" >/dev/null; then
            printf '%s\n' "$prefix"
            return 0
        fi
    done
    return 1
}

find_rime_data_dir() {
    for dir in \
        "${KEYTAO_RIME_SHARED_DATA_DIR:-}" \
        "${RIME_SHARED_DATA_DIR:-}" \
        "${RIME_DATA_DIR:-}" \
        "$VENDOR_DIR/rime-data" \
        "/Library/Input Methods/Squirrel.app/Contents/SharedSupport" \
        "/opt/homebrew/share/rime-data" \
        "/usr/local/share/rime-data"; do
        [ -n "$dir" ] || continue
        if [ -f "$dir/default.yaml" ]; then
            printf '%s\n' "$dir"
            return 0
        fi
    done
    return 1
}

RIME_PREFIX_RESOLVED="$(find_rime_prefix || true)"
if [ -z "$RIME_PREFIX_RESOLVED" ]; then
    echo "ERROR: librime development files were not found." >&2
    echo "Install or provide librime, or set RIME_PREFIX/RIME_INCLUDE_DIR/RIME_LIB_DIR." >&2
    exit 1
fi
export RIME_INCLUDE_DIR="${RIME_INCLUDE_DIR:-$RIME_PREFIX_RESOLVED/include}"
export RIME_LIB_DIR="${RIME_LIB_DIR:-$RIME_PREFIX_RESOLVED/lib}"
export BINDGEN_EXTRA_CLANG_ARGS="${BINDGEN_EXTRA_CLANG_ARGS:-} -I$RIME_INCLUDE_DIR"

RIME_DATA_DIR="$(find_rime_data_dir || true)"
if [ -z "$RIME_DATA_DIR" ]; then
    echo "ERROR: rime-data was not found." >&2
    echo "Set KEYTAO_RIME_SHARED_DATA_DIR or install Squirrel/Homebrew rime-data." >&2
    exit 1
fi

echo "==> Building macOS IME runtime..."
export KEYTAO_RIME_SHARED_DATA_DIR="$RIME_DATA_DIR"
LIBJD_ENGINE_DIR="$(mktemp -d)"
trap 'rm -rf "$LIBJD_ENGINE_DIR"' EXIT
python3 "$PROJECT_DIR/scripts/bundle-libjd-engine.py" macos-universal "$LIBJD_ENGINE_DIR" "$LIBJD_ENGINE_DIR"
KEYTAO_MACOS_BUILD_DIR="$IME_BUILD_DIR" \
    KEYTAO_BUNDLED_LIBJD_DIR="$LIBJD_ENGINE_DIR" \
    KEYTAO_CODESIGN_IDENTITY="-" \
    "$PROJECT_DIR/crates/keytao-macos-ime/build.sh" --release --skip-pkg --use-app-rime-data

echo "==> Building KeyTao Flutter macOS app bundle..."
# Incremental builds can retain an invalid outer seal. Remove only the app,
# preserving Flutter's build cache and the other products in this directory.
rm -rf "$MAIN_APP"
(
    cd "$FLUTTER_DIR"
    flutter build macos --release --build-name "$PACKAGE_VERSION"
)
IME_APP="$IME_BUILD_DIR/KeyTao.app"
if [ ! -d "$MAIN_APP" ]; then
    echo "ERROR: Flutter main app bundle was not produced." >&2
    exit 1
fi
if [ ! -d "$IME_APP" ]; then
    echo "ERROR: macOS IME bundle was not produced." >&2
    exit 1
fi

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $PACKAGE_VERSION" "$MAIN_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUNDLE_VERSION" "$MAIN_APP/Contents/Info.plist"

MAIN_BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$MAIN_APP/Contents/Info.plist" 2>/dev/null || true)"
IME_BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw -o - "$IME_APP/Contents/Info.plist" 2>/dev/null || true)"
if [ "$MAIN_BUNDLE_ID" = "$IME_BUNDLE_ID" ]; then
    echo "ERROR: main app and IME bundle identifiers are the same: $MAIN_BUNDLE_ID" >&2
    exit 1
fi
if [ "$MAIN_BUNDLE_ID" != "ink.rea.keytao-app" ]; then
    echo "ERROR: unexpected main app bundle identifier: ${MAIN_BUNDLE_ID:-<empty>}" >&2
    exit 1
fi
if [ "$IME_BUNDLE_ID" != "ink.rea.inputmethod.keytao" ]; then
    echo "ERROR: unexpected IME bundle identifier: ${IME_BUNDLE_ID:-<empty>}" >&2
    exit 1
fi

# Flutter's bundle-rime.sh already copies the runtime and resources.
MAIN_FRAMEWORKS_DIR="$MAIN_APP/Contents/Frameworks"
bash "$PROJECT_DIR/scripts/build-macos-ime-lm.sh" "$LIBRIME_VERSION" "$RIME_LIB_DIR" \
    "$MAIN_FRAMEWORKS_DIR/rime-plugins/librime-ime-lm.dylib"
cp "$MAIN_FRAMEWORKS_DIR/rime-plugins/librime-ime-lm.dylib" "$IME_APP/Contents/Frameworks/rime-plugins/"
ime_plugin_dir="$IME_APP/Contents/Frameworks/rime-plugins"
# The system IME bundles librime under its full SONAME, while Flutter keeps the major SONAME.
ime_rime_name="$(otool -L "$ime_plugin_dir/librime-lua.dylib" |
    awk '/^[[:space:]]+@rpath\/librime\./ {print $1; exit}')"
[[ -f "$IME_APP/Contents/Frameworks/${ime_rime_name#@rpath/}" ]] || {
    echo "Missing system IME librime dependency: $ime_rime_name" >&2; exit 1;
}
if [[ "$ime_rime_name" != @rpath/librime.1.dylib ]]; then
    install_name_tool -change @rpath/librime.1.dylib "$ime_rime_name" "$ime_plugin_dir/librime-ime-lm.dylib"
fi
for bundle in "$MAIN_APP" "$IME_APP"; do
    cp "$FLUTTER_DIR/assets/licenses/chinese-ime-lm-"{LICENSE,NOTICE}.txt "$bundle/Contents/Resources/"
done
if [ ! -f "$MAIN_FRAMEWORKS_DIR/rime-plugins/librime-lua.dylib" ]; then
    echo "ERROR: macOS main app bundle is missing rime-plugins/librime-lua.dylib" >&2
    exit 1
fi
cp "$LIBJD_ENGINE_DIR/libjd-engine.dylib" "$MAIN_FRAMEWORKS_DIR/"
cp "$LIBJD_ENGINE_DIR/libjd-engine-LICENSE.txt" "$LIBJD_ENGINE_DIR/libjd-engine-SOURCE.txt" "$MAIN_APP/Contents/Resources/"
python3 "$PROJECT_DIR/scripts/prune-unused-flutter-fonts.py" \
    "$MAIN_FRAMEWORKS_DIR/App.framework/Resources/flutter_assets"

echo "==> Re-signing KeyTao macOS app bundle..."
ENTITLEMENTS="$PKG_BUILD_DIR/app.entitlements.plist"
rm -rf "$PKG_BUILD_DIR"
mkdir -p "$PKG_BUILD_DIR"
cat > "$ENTITLEMENTS" << 'ENTEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><false/>
<key>com.apple.security.cs.disable-library-validation</key><true/>
</dict></plist>
ENTEOF

APPLE_DEV_CERT=""
if [ "${CI:-}" != "true" ]; then
    APPLE_DEV_CERT="$(security find-identity -v -p codesigning 2>/dev/null \
        | grep "Apple Development" | head -1 | sed 's/.*"\(.*\)"/\1/' || true)"
fi
if [ -n "${KEYTAO_CODESIGN_IDENTITY:-}" ]; then
    SIGN_ID="$KEYTAO_CODESIGN_IDENTITY"
elif [ -n "$APPLE_DEV_CERT" ]; then
    SIGN_ID="$APPLE_DEV_CERT"
else
    SIGN_ID="-"
fi
echo "    Using signing identity: $SIGN_ID"
sign_bundle() {
    local bundle="$1" entitlements="$2" code main_exec
    main_exec="$(plutil -extract CFBundleExecutable raw -o - "$bundle/Contents/Info.plist" 2>/dev/null || true)"
    # Sign from the inside out: dylibs, nested frameworks, auxiliary executables (without IME entitlements), app.
    while IFS= read -r -d '' code; do
        codesign --force --sign "$SIGN_ID" ${CODESIGN_TIMESTAMP_ARGS[@]+"${CODESIGN_TIMESTAMP_ARGS[@]}"} \
            --options runtime --entitlements "$entitlements" "$code"
    done < <(find "$bundle/Contents/Frameworks" -depth \( -type f -name '*.dylib' -o -type d -name '*.framework' \) -print0)
    while IFS= read -r -d '' code; do
        if [ "$(basename "$code")" = "$main_exec" ]; then
            continue
        fi
        codesign --force --sign "$SIGN_ID" ${CODESIGN_TIMESTAMP_ARGS[@]+"${CODESIGN_TIMESTAMP_ARGS[@]}"} \
            --options runtime "$code"
    done < <(find "$bundle/Contents/MacOS" -maxdepth 1 -type f -print0)
    codesign --force --sign "$SIGN_ID" ${CODESIGN_TIMESTAMP_ARGS[@]+"${CODESIGN_TIMESTAMP_ARGS[@]}"} \
        --options runtime --entitlements "$entitlements" "$bundle"
    codesign --verify --deep --strict --verbose=2 "$bundle"
}

notarize_and_staple_dmg() {
    local dmg_path="$1"
    local notary_timeout="${KEYTAO_NOTARY_TIMEOUT:-30m}"
    local submit_json="" submit_rc=0 status="" submission_id=""

    echo "==> Submitting DMG for notarization: $dmg_path"
    if submit_json="$(xcrun notarytool submit "$dmg_path" \
        --key "$KEYTAO_NOTARY_KEY_FILE" \
        --key-id "$KEYTAO_NOTARY_KEY_ID" \
        --issuer "$KEYTAO_NOTARY_ISSUER_ID" \
        --wait \
        --timeout "$notary_timeout" \
        --output-format json)"; then
        submit_rc=0
    else
        submit_rc=$?
    fi

    if [ -n "$submit_json" ]; then
        {
            IFS= read -r status || true
            IFS= read -r submission_id || true
        } < <(
            python3 -c '
import json, sys
try:
    data = json.loads(sys.stdin.read())
except Exception:
    data = {}
if not isinstance(data, dict):
    data = {}
print(str(data.get("status") or "").replace("\n", " "))
print(str(data.get("id") or "").replace("\n", " "))
' <<<"$submit_json"
        )
    fi

    if [ "$submit_rc" -ne 0 ] || [ "$status" != "Accepted" ]; then
        echo "ERROR: notarization failed for $dmg_path (exit=$submit_rc, status=${status:-<none>}, id=${submission_id:-<none>})" >&2
        if [ -n "$submit_json" ]; then
            printf '%s\n' "$submit_json" >&2
        fi
        if [ -n "$submission_id" ]; then
            echo "==> Fetching notarization log for submission $submission_id..." >&2
            xcrun notarytool log "$submission_id" \
                --key "$KEYTAO_NOTARY_KEY_FILE" \
                --key-id "$KEYTAO_NOTARY_KEY_ID" \
                --issuer "$KEYTAO_NOTARY_ISSUER_ID" >&2 || true
        fi
        exit 1
    fi

    echo "==> Notarization accepted (id=$submission_id); stapling ticket..."
    xcrun stapler staple "$dmg_path"
}
sign_bundle "$MAIN_APP" "$ENTITLEMENTS"
sign_bundle "$IME_APP" "$PROJECT_DIR/crates/keytao-macos-ime/dev.entitlements.plist"

PKG_PAYLOAD="$PKG_BUILD_DIR/payload"
PKG_SCRIPTS="$PKG_BUILD_DIR/scripts"
PKG_COMPONENTS="$PKG_BUILD_DIR/KeyTao-components.plist"
mkdir -p "$PKG_SCRIPTS"
find "$PKG_SCRIPTS" \( -name '._*' -o -name '.DS_Store' \) -delete

cat > "$PKG_COMPONENTS" << 'PLISTEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
  <dict>
    <key>BundleHasStrictIdentifier</key>
    <false/>
    <key>BundleIsRelocatable</key>
    <false/>
    <key>BundleIsVersionChecked</key>
    <true/>
    <key>BundleOverwriteAction</key>
    <string>upgrade</string>
    <key>RootRelativeBundlePath</key>
    <string>Applications/KeyTao.app</string>
  </dict>
  <dict>
    <key>BundleHasStrictIdentifier</key>
    <false/>
    <key>BundleIsRelocatable</key>
    <false/>
    <key>BundleIsVersionChecked</key>
    <true/>
    <key>BundleOverwriteAction</key>
    <string>upgrade</string>
    <key>RootRelativeBundlePath</key>
    <string>Library/Input Methods/KeyTao.app</string>
  </dict>
</array>
</plist>
PLISTEOF

cat > "$PKG_SCRIPTS/postinstall" << 'SCRIPTEOF'
#!/bin/bash
killall keytao-voice 2>/dev/null || true
killall KeyTaoIME 2>/dev/null || true
killall imklaunchagent 2>/dev/null || true
killall TextInputMenuAgent 2>/dev/null || true
sleep 2
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "/Applications/KeyTao.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "/Library/Input Methods/KeyTao.app"
xattr -dr com.apple.quarantine "/Applications/KeyTao.app" 2>/dev/null || true
xattr -dr com.apple.provenance "/Applications/KeyTao.app" 2>/dev/null || true
xattr -dr com.apple.quarantine "/Library/Input Methods/KeyTao.app" 2>/dev/null || true
xattr -dr com.apple.provenance "/Library/Input Methods/KeyTao.app" 2>/dev/null || true
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --register-input-source || true
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --disable-legacy-input-sources || true
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --enable-input-source || true
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --select-input-source || true
"/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" --list-input-sources || true
if [[ -z "${CI:-}" && "${3:-/}" == "/" ]]; then
    console_uid="$(/usr/bin/stat -f %u /dev/console 2>/dev/null || true)"
    if [[ "$console_uid" =~ ^[0-9]+$ && "$console_uid" -ne 0 ]]; then
        console_user="$(/usr/bin/id -nu "$console_uid" 2>/dev/null || true)"
        case "$console_user" in
            ''|root|loginwindow|_mbsetupuser) ;;
            *)
                as_console_user=(/bin/launchctl asuser "$console_uid" /usr/bin/sudo -u "$console_user")
                # Refresh input source metadata and built-in theme compilation in the console session after an upgrade.
                "${as_console_user[@]}" \
                    "/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" \
                    --register-input-source || true
                "${as_console_user[@]}" \
                    "/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME" \
                    --refresh-theme || true
                if [[ -z "${COMMAND_LINE_INSTALL:-}" ]]; then
                    "${as_console_user[@]}" /usr/bin/open -a "/Applications/KeyTao.app" || true
                fi
                ;;
        esac
    fi
fi
exit 0
SCRIPTEOF
chmod +x "$PKG_SCRIPTS/postinstall"

PKG_REPACK_DIR="$PKG_BUILD_DIR/repack"
PKG_EXPANDED_DIR="$PKG_REPACK_DIR/expanded"
PKG_FLAT_DIR="$PKG_REPACK_DIR/flat"
PKG_CLEAN_OUTPUT="$PKG_REPACK_DIR/KeyTao.clean.pkg"
mkdir -p "$PKG_OUTPUT_DIR"

for arch in "${PACKAGE_ARCHS[@]}"; do
    echo "==> Building KeyTao installer pkg ($arch)..."
    rm -rf "$PKG_PAYLOAD"
    mkdir -p "$PKG_PAYLOAD/Applications" "$PKG_PAYLOAD/Library/Input Methods"
    payload_main_app="$PKG_PAYLOAD/Applications/KeyTao.app"
    payload_ime_app="$PKG_PAYLOAD/Library/Input Methods/KeyTao.app"
    output="$PKG_BUILD_DIR/keytao-app-${PACKAGE_VERSION}-macos"
    if [[ "$arch" == universal ]]; then
        ditto --noextattr --norsrc "$MAIN_APP" "$payload_main_app"
        ditto --noextattr --norsrc "$IME_APP" "$payload_ime_app"
    else
        output+="-$arch"
        ditto --noextattr --norsrc --arch "$arch" "$MAIN_APP" "$payload_main_app"
        ditto --noextattr --norsrc --arch "$arch" "$IME_APP" "$payload_ime_app"
    fi
    final_output="$PKG_OUTPUT_DIR/$(basename "$output")"
    find "$PKG_PAYLOAD" \( -name '._*' -o -name '.DS_Store' \) -delete
    xattr -cr "$PKG_PAYLOAD" 2>/dev/null || true
    xattr -cr "$PKG_SCRIPTS" 2>/dev/null || true
    find "$PKG_PAYLOAD" -exec xattr -d com.apple.provenance {} \; 2>/dev/null || true
    find "$PKG_SCRIPTS" -exec xattr -d com.apple.provenance {} \; 2>/dev/null || true
    if [[ "$arch" != universal ]]; then
        sign_bundle "$payload_main_app" "$ENTITLEMENTS"
        sign_bundle "$payload_ime_app" "$PROJECT_DIR/crates/keytao-macos-ime/dev.entitlements.plist"
    fi

    if [[ "$arch" == arm64 ]]; then
        cat > "$PKG_SCRIPTS/preinstall" << 'SCRIPTEOF'
#!/bin/bash
if [[ "$(/usr/bin/uname -m)" != arm64 && "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null)" != 1 ]]; then
    echo "ERROR: This KeyTao installer requires an Apple silicon Mac." >&2
    exit 1
fi
SCRIPTEOF
        chmod +x "$PKG_SCRIPTS/preinstall"
    else
        rm -f "$PKG_SCRIPTS/preinstall"
    fi

    pkgbuild \
        --root "$PKG_PAYLOAD" \
        --component-plist "$PKG_COMPONENTS" \
        --scripts "$PKG_SCRIPTS" \
        --identifier "ink.rea.keytao-app.pkg" \
        --version "$PACKAGE_VERSION" \
        --install-location "/" \
        "$output.pkg"

    echo "==> Removing AppleDouble metadata from installer pkg..."
    rm -rf "$PKG_REPACK_DIR"
    mkdir -p "$PKG_FLAT_DIR"
    pkgutil --expand "$output.pkg" "$PKG_EXPANDED_DIR"
    cp "$PKG_EXPANDED_DIR/PackageInfo" "$PKG_FLAT_DIR/PackageInfo"
    mkbom -s "$PKG_PAYLOAD" "$PKG_FLAT_DIR/Bom"
    (
        cd "$PKG_PAYLOAD"
        find . -print | LC_ALL=C sort | COPYFILE_DISABLE=1 cpio -o --format odc 2>/dev/null | gzip -c
    ) > "$PKG_FLAT_DIR/Payload"
    (
        cd "$PKG_SCRIPTS"
        find . -print | LC_ALL=C sort | COPYFILE_DISABLE=1 cpio -o --format odc 2>/dev/null | gzip -c
    ) > "$PKG_FLAT_DIR/Scripts"
    (
        cd "$PKG_FLAT_DIR"
        xar --compression gzip \
            --no-compress='Payload' \
            --no-compress='Scripts' \
            --prop-exclude='.*' \
            -cf "$PKG_CLEAN_OUTPUT" \
            Bom Payload Scripts PackageInfo
    )
    mv "$PKG_CLEAN_OUTPUT" "$output.pkg"
    rm -rf "$PKG_REPACK_DIR"

    if [ "$RELEASE_SIGNING" -eq 1 ]; then
        echo "==> Signing installer pkg ($arch)..."
        productsign --timestamp --sign "$KEYTAO_INSTALLER_IDENTITY" "$output.pkg" "$output.signed.pkg"
        mv -f "$output.signed.pkg" "$output.pkg"
    fi

    "$PROJECT_DIR/scripts/package-macos-dmg.sh" "$output.pkg" "$output.dmg"
    case "$SIGN_ID" in
        -) ;;
        *) codesign --force --sign "$SIGN_ID" ${CODESIGN_TIMESTAMP_ARGS[@]+"${CODESIGN_TIMESTAMP_ARGS[@]}"} "$output.dmg" ;;
    esac
    if [ "$RELEASE_SIGNING" -eq 1 ]; then
        notarize_and_staple_dmg "$output.dmg"
    fi
    mv -f "$output.pkg" "$final_output.pkg"
    mv -f "$output.dmg" "$final_output.dmg"
    echo "==> pkg complete: $final_output.pkg"
done
echo "    /Applications/KeyTao.app"
echo "    /Library/Input Methods/KeyTao.app"
