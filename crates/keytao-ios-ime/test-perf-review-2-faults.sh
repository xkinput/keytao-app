#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

FIXTURES_DIR="$BUILD_DIR/fixtures"
mkdir -p "$FIXTURES_DIR/themes" "$FIXTURES_DIR/keyboards"

DUMPER="$BUILD_DIR/dumper"
mkdir -p "$DUMPER/src"
cat > "$DUMPER/Cargo.toml" <<EOF
[package]
name = "review2-fault-dumper"
version = "0.1.0"
edition = "2021"
[dependencies]
keytao-theme = { path = "$IOS_IME_DIR/../keytao-theme" }
[workspace]
EOF

cat > "$DUMPER/src/main.rs" <<'EOF'
use keytao_theme::{
    keyboard_store, resolve_keyboard_from_paths, resolve_theme_from_paths_with_system_scheme,
    resolved_keyboard_json, resolved_theme_json, theme_store, EffectiveColorScheme,
};
use std::path::PathBuf;

fn main() {
    let out = PathBuf::from(std::env::args().nth(1).unwrap());
    let tmp = out.join("_work");
    std::fs::create_dir_all(&tmp).unwrap();
    let theme_path = tmp.join("theme.yaml");
    let kb_path = tmp.join("keyboard.yaml");

    if theme_store::apply_theme(&theme_path, "keytao.blank").is_ok() {
        let resolved = resolve_theme_from_paths_with_system_scheme(None, Some(&theme_path), EffectiveColorScheme::Light);
        if let Ok(json) = resolved_theme_json(&resolved) {
            std::fs::write(out.join("themes/keytao_blank-light.json"), json).unwrap();
        }
    }
    if keyboard_store::apply_keyboard(&kb_path, "keytao.qwerty26").is_ok() {
        if let Ok(resolved) = resolve_keyboard_from_paths(None, Some(&kb_path)) {
            if let Ok(json) = resolved_keyboard_json(&resolved) {
                std::fs::write(out.join("keyboards/keytao_qwerty26.json"), json).unwrap();
            }
        }
    }
    let _ = std::fs::remove_dir_all(&tmp);
}
EOF

touch "$IOS_IME_DIR/../keytao-theme/src/lib.rs" 2>/dev/null || true
cargo run --quiet --manifest-path "$DUMPER/Cargo.toml" -- "$FIXTURES_DIR"

python3 - "$IOS_IME_DIR/../keytao-core-ffi/include/keytao_core.h" "$BUILD_DIR/stubs.c" <<'PY'
import re, sys
hdr = open(sys.argv[1]).read()
out = [
    '#include <stdbool.h>',
    '#include <stddef.h>',
    '#include <stdint.h>',
    '#include <stdlib.h>',
    '#include <string.h>',
    '',
]
implemented = {
    'keytao_resolve_theme_json_with_system_scheme',
    'keytao_resolve_keyboard_json',
    'keytao_free_string',
    'keytao_utf16_offset_from_chars',
    'keytao_init',
    'keytao_create_session',
    'keytao_engine_capabilities',
    'keytao_session_capabilities',
    'keytao_text_to_keysym',
    'keytao_schema_availability_json',
    'keytao_isolated_schema_state_at',
    'keytao_engine_enabled_at',
    'keytao_session_state_json',
    'keytao_session_process_key_json',
    'keytao_session_select_candidate_json',
    'keytao_session_clear_composition_json',
    'keytao_session_reset_json',
    'keytao_session_set_ascii_mode_json',
    'keytao_session_set_input_policy_json',
    'keytao_session_raw_input',
    'keytao_session_candidates_json',
    'keytao_set_prediction_callback',
}
for m in re.finditer(r'^([A-Za-z_][A-Za-z0-9_ *\t]+?)\b(keytao_[a-z0-9_]+)\s*\(([^;]*)\)\s*;', hdr, re.M):
    ret, name, params = m.group(1).strip(), m.group(2), m.group(3).strip()
    if name in implemented:
        continue
    body = '' if ret == 'void' else ('return NULL;' if '*' in ret else ('return false;' if ret == 'bool' else 'return 0;'))
    out.append(f'{ret} {name}({params}) {{ {body} }}')
open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
PY

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
xcrun --sdk macosx clang -O2 -target "$ARCH-apple-ios15.0-macabi" -isysroot "$SDKROOT" \
    -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"
xcrun --sdk macosx swiftc \
    -O -j 4 \
    -target "$ARCH-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    "$SOURCES"/*.swift \
    "$IOS_IME_DIR/Tests/PerfReview2FaultTests/main.swift" \
    -o "$BUILD_DIR/perf-review-2-fault-tests"

cp "$SOURCES/Resources/default-theme-light.json" \
   "$SOURCES/Resources/keytao_ios_ime.json" \
   "$SOURCES/Resources/keytao_icons.ttf" \
   "$SOURCES/Resources/keytao-logo.png" \
   "$BUILD_DIR/"

USER_DIR="$BUILD_DIR/userdata"
mkdir -p "$USER_DIR"
KEYTAO_IOS_USER_DATA_DIR="$USER_DIR" \
    "$BUILD_DIR/perf-review-2-fault-tests" "$FIXTURES_DIR" "$USER_DIR"
