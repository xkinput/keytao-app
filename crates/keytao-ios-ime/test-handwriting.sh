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
    '#include <stdatomic.h>',
    '#include <mach/mach.h>',
    '',
    'typedef void (malloc_logger_t)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);',
    'extern malloc_logger_t *malloc_logger;',
    'static atomic_uint_fast64_t kt_allocs = 0;',
    'static atomic_uint_fast64_t kt_bytes = 0;',
    'static void kt_malloc_log(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip) {',
    '    (void)arg1; (void)result; (void)skip;',
    '    if ((type & 2) != 0) {',
    '        uint64_t sz = ((type & 4) != 0) ? (uint64_t)arg3 : (uint64_t)arg2;',
    '        atomic_fetch_add_explicit(&kt_allocs, 1, memory_order_relaxed);',
    '        atomic_fetch_add_explicit(&kt_bytes, sz, memory_order_relaxed);',
    '    }',
    '}',
    'void kt_alloc_start(void) {',
    '    atomic_store(&kt_allocs, 0);',
    '    atomic_store(&kt_bytes, 0);',
    '    malloc_logger = kt_malloc_log;',
    '}',
    'void kt_alloc_stop(void) { malloc_logger = NULL; }',
    'uint64_t kt_alloc_count(void) { return atomic_load(&kt_allocs); }',
    'uint64_t kt_alloc_bytes(void) { return atomic_load(&kt_bytes); }',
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
skip = {
    'keytao_free_string',
    'keytao_utf16_offset_from_chars',
    'keytao_resolve_keyboard_json',
    'keytao_engine_enabled_at',
    'keytao_apply_keyboard',
    'keytao_handwriting_model_info_json',
    'keytao_handwriting_model_is_ready',
    'keytao_handwriting_models_dir',
    'keytao_handwriting_load_file',
    'keytao_handwriting_load_bytes',
    'keytao_handwriting_unload',
    'keytao_handwriting_recognize_json',
    'keytao_handwriting_session_new',
    'keytao_handwriting_session_free',
    'keytao_handwriting_session_stroke_down_json',
    'keytao_handwriting_session_stroke_up_json',
    'keytao_handwriting_session_stroke_cancel_json',
    'keytao_handwriting_session_recognition_result_json',
    'keytao_handwriting_session_timer_fired_json',
    'keytao_handwriting_session_select_candidate_json',
    'keytao_handwriting_session_backspace_json',
    'keytao_handwriting_session_before_key_commit_json',
    'keytao_handwriting_session_invalidate_replace_json',
    'keytao_handwriting_session_reset_json',
    'keytao_handwriting_session_state_json',
}
for m in re.finditer(r'^([A-Za-z_][A-Za-z0-9_ *\t]+?)\b(keytao_[a-z0-9_]+)\s*\(([^;]*)\)\s*;', hdr, re.M):
    ret, name, args = m.group(1).strip(), m.group(2), m.group(3).strip()
    if name in skip:
        continue
    body = '' if ret == 'void' else ('return NULL;' if '*' in ret else ('return false;' if ret == 'bool' else 'return 0;'))
    out.append(f'{ret} {name}({args}) {{ {body} }}')
open(sys.argv[2], 'w').write('\n'.join(out) + '\n')
PY

# Extract the golden keytao.handwriting resolved JSON for layout & screenshot tests.
python3 - "$IOS_IME_DIR/../keytao-theme/tests/fixtures/keyboard-layouts-golden.txt" "$BUILD_DIR/handwriting-layout.json" <<'PY'
import sys
for line in open(sys.argv[1], 'r', encoding='utf-8'):
    if line.startswith('keytao.handwriting yaml\t'):
        open(sys.argv[2], 'w', encoding='utf-8').write(line.split('\t', 1)[1])
        sys.exit(0)
sys.stderr.write('keytao.handwriting yaml entry not found in keyboard-layouts-golden.txt\n')
sys.exit(1)
PY

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
xcrun --sdk macosx clang -O2 -target "$(uname -m)-apple-ios15.0-macabi" -isysroot "$SDKROOT" -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"
xcrun --sdk macosx swiftc \
    -O \
    -j 4 \
    -target "$(uname -m)-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    "$SOURCES"/*.swift \
    "$IOS_IME_DIR/Tests/HandwritingTests/main.swift" \
    -o "$BUILD_DIR/handwriting-tests"

cp "$SOURCES/Resources/default-theme-light.json" "$SOURCES/Resources/keytao_ios_ime.json" "$SOURCES/Resources/keytao_icons.ttf" "$BUILD_DIR/"
KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
"$BUILD_DIR/handwriting-tests" \
    "$IOS_IME_DIR/../keytao-theme/tests/fixtures/default-ios-light.json" \
    "$IOS_IME_DIR/../keytao-theme/tests/fixtures/default-ios-dark.json" \
    "$BUILD_DIR/handwriting-layout.json" \
    "$SOURCES/Resources/keytao_ios_ime.json" \
    "$@"
