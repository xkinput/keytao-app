#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

PRESS_FX_SOURCE="${KEYTAO_IOS_PRESS_FX_TEST_SOURCE:-$SOURCES/KeyTaoIOSPressFx.swift}"
xcrun swiftc -warnings-as-errors -module-cache-path "$BUILD_DIR/module-cache" \
    -o "$BUILD_DIR/press-fx-tests" \
    "$PRESS_FX_SOURCE" \
    "$IOS_IME_DIR/Tests/PressFxTests/main.swift"
"$BUILD_DIR/press-fx-tests"

if [[ -n "${KEYTAO_IOS_PRESS_FX_TEST_SOURCE:-}" ]]; then
    exit 0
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
    '',
]
implemented = {
    'keytao_resolve_theme_json_with_system_scheme',
    'keytao_resolve_keyboard_json',
    'keytao_free_string',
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
# Runners may have Reduce Motion on, which switches every effect off. The test answers for the system.
out.append('bool UIAccessibilityIsReduceMotionEnabled(void) { return getenv("KEYTAO_TEST_REDUCE_MOTION") != NULL; }')
open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
PY

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
xcrun --sdk macosx clang -O2 -target "$ARCH-apple-ios15.0-macabi" -isysroot "$SDKROOT" \
    -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"
xcrun --sdk macosx swiftc \
    -j 4 \
    -target "$ARCH-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    "$SOURCES"/*.swift \
    "$IOS_IME_DIR/Tests/PressFxTests/RenderTests.swift" \
    -o "$BUILD_DIR/press-fx-render-tests"

cp "$SOURCES/Resources/default-theme-light.json" \
   "$SOURCES/Resources/keytao_ios_ime.json" \
   "$SOURCES/Resources/keytao_icons.ttf" \
   "$SOURCES/Resources/keytao-logo.png" \
   "$BUILD_DIR/"

USER_DIR="$BUILD_DIR/userdata"
mkdir -p "$USER_DIR"
KEYTAO_IOS_USER_DATA_DIR="$USER_DIR" \
    "$BUILD_DIR/press-fx-render-tests" \
    "$IOS_IME_DIR/Tests/PressFxTests/fixtures/midnight-fireworks-dark.json" \
    "$IOS_IME_DIR/Tests/PressFxTests/fixtures/first-snow-light.json" \
    "$@"
