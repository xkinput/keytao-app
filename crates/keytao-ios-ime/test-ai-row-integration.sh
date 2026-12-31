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
    '',
    'typedef void (malloc_logger_t)(uint32_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uint32_t);',
    'extern malloc_logger_t *malloc_logger;',
    'static atomic_uint_fast64_t kt_allocs = 0;',
    'static atomic_uint_fast64_t kt_bytes = 0;',
    'static void kt_malloc_log(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result, uint32_t skip) {',
    '    (void)arg1; (void)result; (void)skip;',
    '    // MALLOC_LOG_TYPE_ALLOCATE = 2, MALLOC_LOG_TYPE_HAS_ZONE = 8',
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
    '',
]
skip = {
    'keytao_resolve_theme_json_with_system_scheme',
    'keytao_resolve_keyboard_json',
    'keytao_free_string',
    'keytao_utf16_offset_from_chars',
    'keytao_init',
    'keytao_create_session',
    'keytao_session_state_json',
    'keytao_session_process_key_json',
    'keytao_session_select_candidate_json',
    'keytao_session_clear_composition_json',
    'keytao_session_commit_composition_json',
    'keytao_session_reset_json',
    'keytao_session_set_ascii_mode_json',
    'keytao_session_set_input_policy_json',
    'keytao_session_raw_input',
    'keytao_session_loaded_package_key',
    'keytao_session_list_schemas_json',
    'keytao_session_select_schema_json',
    'keytao_session_list_switcher_packages_json',
    'keytao_session_candidate_word_action_global_json',
    'keytao_quick_add_user_word_json',
    'keytao_engine_enabled_at',
    'keytao_clear_prediction_context',
    'keytao_sync_input_habits',
    'keytao_session_mark_prediction_in_use',
    'keytao_session_forget_habit_suggestion_json',
    'keytao_set_prediction_callback',
    'keytao_set_custom_prediction_provider',
    'keytao_schema_availability_json',
    'keytao_isolated_schema_state_at',
    'keytao_engine_capabilities',
    'keytao_text_to_keysym',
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
xcrun --sdk macosx clang -O2 -target "$(uname -m)-apple-ios15.0-macabi" -isysroot "$SDKROOT" -c "$BUILD_DIR/stubs.c" -o "$BUILD_DIR/stubs.o"
xcrun --sdk macosx swiftc \
    -j 4 \
    -target "$(uname -m)-apple-ios15.0-macabi" \
    -sdk "$SDKROOT" \
    -Fsystem "$SDKROOT/System/iOSSupport/System/Library/Frameworks" \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -I "$IOS_IME_DIR/Sources/CKeytaoCore" \
    -Xfrontend -disable-autolink-library -Xfrontend keytao_core_ffi \
    "$BUILD_DIR/stubs.o" \
    "$SOURCES"/*.swift \
    "$IOS_IME_DIR/Tests/AiRowIntegrationTests/main.swift" \
    -o "$BUILD_DIR/ai-row-integration-tests"

cp "$SOURCES/Resources/default-theme-light.json" "$SOURCES/Resources/keytao_ios_ime.json" "$SOURCES/Resources/keytao_icons.ttf" "$BUILD_DIR/"
KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
"$BUILD_DIR/ai-row-integration-tests" \
    "$IOS_IME_DIR/../keytao-theme/tests/fixtures/default-ios-light.json" \
    "$SOURCES/Resources/keytao_ios_ime.json" \
    "$@"
