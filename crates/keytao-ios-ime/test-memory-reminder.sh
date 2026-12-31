#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

python3 - "$IOS_IME_DIR/../keytao-core-ffi/include/keytao_core.h" "$BUILD_DIR/stubs.c" <<'PY'
import re, sys
hdr = open(sys.argv[1]).read()
out = [
    '#include <stdbool.h>',
    '#include <stddef.h>',
    '#include <stdint.h>',
    '#include <stdlib.h>',
    '',
]
for m in re.finditer(r'^([A-Za-z_][A-Za-z0-9_ *\t]+?)\b(keytao_[a-z0-9_]+)\s*\(([^;]*)\)\s*;', hdr, re.M):
    ret, name, args = m.group(1).strip(), m.group(2), m.group(3).strip()
    body = '' if ret == 'void' else ('return NULL;' if '*' in ret else ('return false;' if ret == 'bool' else 'return 0;'))
    out.append(f'{ret} {name}({args}) {{ {body} }}')
open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
PY

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
TARGET="${ARCH}-apple-ios15.0-macabi"

xcrun --sdk macosx clang -target "$TARGET" -isysroot "$SDKROOT" -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"

SWIFT_FILES=()
for f in "$SOURCES"/*.swift; do
    SWIFT_FILES+=("$f")
done

xcrun --sdk macosx swiftc \
    -target "$TARGET" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    -o "$BUILD_DIR/memory-reminder-tests" \
    "${SWIFT_FILES[@]}" \
    "$IOS_IME_DIR/Tests/MemoryReminderTests/main.swift"

cp "$SOURCES/Resources/default-theme-light.json" "$BUILD_DIR/"
KEYTAO_TEST_FONT_PATH="$SOURCES/Resources/keytao_icons.ttf" \
    KEYTAO_IOS_IME_DIR="$IOS_IME_DIR" \
    "$BUILD_DIR/memory-reminder-tests" "$@"
