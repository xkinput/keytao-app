#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

python3 - "$IOS_IME_DIR/../keytao-core-ffi/include/keytao_core.h" "$BUILD_DIR/stubs.c" <<'PY'
import re, sys
hdr = open(sys.argv[1]).read()
out = ['#include <stdbool.h>', '#include <stddef.h>', '#include <stdint.h>', '']
skip = {
    'keytao_resolve_theme_json_with_system_scheme',
    'keytao_resolve_keyboard_json',
    'keytao_free_string',
    'keytao_utf16_offset_from_chars',
}
for m in re.finditer(r'^([A-Za-z_][A-Za-z0-9_ *\t]+?)\b(keytao_[a-z0-9_]+)\s*\(([^;]*)\)\s*;', hdr, re.M):
    ret, name, args = m.group(1).strip(), m.group(2), m.group(3).strip()
    if name in skip:
        continue
    body = '' if ret == 'void' else ('return NULL;' if '*' in ret else ('return false;' if ret == 'bool' else 'return 0;'))
    out.append(f'{ret} {name}({args}) {{ {body} }}')
open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
PY

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
xcrun --sdk macosx clang -target "$(uname -m)-apple-ios15.0-macabi" -isysroot "$SDKROOT" -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"
xcrun --sdk macosx swiftc \
    -target "$(uname -m)-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    "$SOURCES"/*.swift \
    "$IOS_IME_DIR/Tests/RimeSwitchPanelTests/main.swift" \
    -o "$BUILD_DIR/rime-switch-panel-tests"

cp "$SOURCES/Resources/default-theme-light.json" "$SOURCES/Resources/keytao_ios_ime.json" "$SOURCES/Resources/keytao_icons.ttf" "$BUILD_DIR/"
"$BUILD_DIR/rime-switch-panel-tests" \
    "$IOS_IME_DIR/../keytao-theme/tests/fixtures/default-ios-light.json" \
    "$SOURCES/Resources/keytao_ios_ime.json" \
    "$IOS_IME_DIR/../keytao-theme/tests/fixtures/keyboard-layouts-golden.txt" \
    "$IOS_IME_DIR/../keytao-theme/keyboards"
