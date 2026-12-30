#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

# Dump all built-in keyboards (and all their variants) + built-in themes from keytao-theme
# so differential tests cover every real layout & theme in the repo.
# Optional --fixtures <dir> reuses a pre-dumped fixture directory for fast iteration.
FIXTURES_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --fixtures) FIXTURES_DIR="$2"; shift 2 ;;
        *) shift ;;
    esac
done
if [ -z "$FIXTURES_DIR" ]; then
FIXTURES_DIR="$BUILD_DIR/fixtures"
mkdir -p "$FIXTURES_DIR/themes" "$FIXTURES_DIR/keyboards"

DUMPER="$BUILD_DIR/dumper"
mkdir -p "$DUMPER/src"
cat > "$DUMPER/Cargo.toml" <<EOF
[package]
name = "review-fixture-dumper"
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

    for id in [
        "keytao.blank",
        "keytao.peach",
        "keytao.phosphor",
        "keytao.flow",
        "keytao.keycap",
        "keytao.ridge",
        "keytao.sky",
        "keytao.leaves",
        "keytao.liquid-glass",
        "keytao.macos",
        "keytao.windows",
        "keytao.gnome",
    ] {
        if theme_store::apply_theme(&theme_path, id).is_ok() {
            for (scheme_name, scheme) in [
                ("light", EffectiveColorScheme::Light),
                ("dark", EffectiveColorScheme::Dark),
            ] {
                let resolved = resolve_theme_from_paths_with_system_scheme(None, Some(&theme_path), scheme);
                if let Ok(json) = resolved_theme_json(&resolved) {
                    let fname = format!("{}-{}.json", id.replace('.', "_"), scheme_name);
                    std::fs::write(out.join("themes").join(fname), json).unwrap();
                }
            }
        }
    }

    let list = keyboard_store::list_keyboards(&kb_path).unwrap_or_default();
    for kb in &list {
        if keyboard_store::apply_keyboard(&kb_path, &kb.id).is_ok() {
            if let Ok(resolved) = resolve_keyboard_from_paths(None, Some(&kb_path)) {
                if let Ok(json) = resolved_keyboard_json(&resolved) {
                    let fname = format!("{}__default.json", kb.id.replace('.', "_"));
                    std::fs::write(out.join("keyboards").join(fname), json).unwrap();
                }
            }
        }
        for v in &kb.variants {
            let ref_id = format!("{}#{}", kb.id, v.id);
            if keyboard_store::apply_keyboard(&kb_path, &ref_id).is_ok() {
                if let Ok(resolved) = resolve_keyboard_from_paths(None, Some(&kb_path)) {
                    if let Ok(json) = resolved_keyboard_json(&resolved) {
                        let fname = format!(
                            "{}__{}.json",
                            kb.id.replace('.', "_"),
                            v.id.replace('.', "_").replace('/', "_")
                        );
                        std::fs::write(out.join("keyboards").join(fname), json).unwrap();
                    }
                }
            }
        }
    }
    let _ = std::fs::remove_dir_all(&tmp);
}
EOF

cargo run --quiet --manifest-path "$DUMPER/Cargo.toml" -- "$FIXTURES_DIR"
fi

python3 - "$IOS_IME_DIR/../keytao-core-ffi/include/keytao_core.h" "$BUILD_DIR/stubs.c" <<'PY'
import re, sys
hdr = open(sys.argv[1]).read()
out = [
    '#include <stdbool.h>',
    '#include <stddef.h>',
    '#include <stdint.h>',
    '#include <stdlib.h>',
    '#include <string.h>',
    '#include <mach/mach.h>',
    '',
    'uint64_t kt_phys_footprint(void) {',
    '    task_vm_info_data_t info;',
    '    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;',
    '    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {',
    '        return (uint64_t)info.phys_footprint;',
    '    }',
    '    return 0;',
    '}',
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
    if ret == 'void':
        body = ''
    elif '*' in ret:
        body = 'return NULL;'
    elif ret == 'bool':
        body = 'return false;'
    else:
        body = 'return 0;'
    out.append(f'{ret} {name}({params}) {{ {body} }}')
open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
PY

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
xcrun --sdk macosx clang -O2 -target "$ARCH-apple-ios15.0-macabi" -isysroot "$SDKROOT" \
    -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"
xcrun --sdk macosx swiftc \
    -O \
    -j 4 \
    -target "$ARCH-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    "$SOURCES"/*.swift \
    "$IOS_IME_DIR/Tests/PerfReviewFaultTests/main.swift" \
    -o "$BUILD_DIR/perf-review-fault-tests"

cp "$SOURCES/Resources/default-theme-light.json" \
   "$SOURCES/Resources/keytao_ios_ime.json" \
   "$SOURCES/Resources/keytao_icons.ttf" \
   "$SOURCES/Resources/keytao-logo.png" \
   "$BUILD_DIR/"

USER_DIR="$BUILD_DIR/userdata"
mkdir -p "$USER_DIR"
KEYTAO_IOS_USER_DATA_DIR="$USER_DIR" \
    "$BUILD_DIR/perf-review-fault-tests" "$FIXTURES_DIR" "$USER_DIR" --memory-50
KEYTAO_IOS_USER_DATA_DIR="$USER_DIR" \
    "$BUILD_DIR/perf-review-fault-tests" "$FIXTURES_DIR" "$USER_DIR"
