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
    '#include <string.h>',
    '#include <dlfcn.h>',
    '',
    'void kt_io_reset(void) { void (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_reset"); if (f) f(); }',
    'void kt_io_set_enabled(bool e) { void (*f)(bool) = dlsym(RTLD_DEFAULT, "kt_io_interpose_set_enabled"); if (f) f(e); }',
    'uint64_t kt_io_open_count(void) { uint64_t (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_open_count"); return f ? f() : 0; }',
    'uint64_t kt_io_dup_opens(void) { uint64_t (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_dup_opens"); return f ? f() : 0; }',
    'char *kt_io_summary(void) { char *(*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_summary"); return f ? f() : strdup(""); }',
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
    'keytao_session_clear_composition_json',
    'keytao_session_reset_json',
    'keytao_session_set_ascii_mode_json',
    'keytao_session_set_input_policy_json',
    'keytao_session_raw_input',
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

cat > "$BUILD_DIR/io_interpose.c" <<'EOF'
#include <fcntl.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <pthread.h>
#include <sys/stat.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
   __attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_##_replacee \
   __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&_replacement, (const void *)(unsigned long)&_replacee };

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_enabled = false;
static uint64_t g_open_count = 0;
static uint64_t g_dup_opens = 0;
static const char *g_filter_prefix = NULL;

typedef struct {
    char path[256];
    uint32_t opens;
} FileStat;

static FileStat g_files[128];
static int g_file_count = 0;

static void record_open(const char *path, int fd) {
    if (!g_enabled || !path || fd < 0) return;
    if (!g_filter_prefix) g_filter_prefix = getenv("KEYTAO_IO_FILTER_PREFIX");
    bool interesting = (strstr(path, "keytao") != NULL || strstr(path, "default-theme") != NULL ||
                        strstr(path, "userdata") != NULL || strstr(path, "config.json") != NULL ||
                        strstr(path, "theme.yaml") != NULL || strstr(path, "keyboard.yaml") != NULL ||
                        strstr(path, "history.json") != NULL || strstr(path, ".keytao-") != NULL);
    if (g_filter_prefix && strstr(path, g_filter_prefix) != NULL) interesting = true;
    if (!interesting) return;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) return;
    pthread_mutex_lock(&g_lock);
    g_open_count++;
    for (int i = 0; i < g_file_count; i++) {
        if (strcmp(g_files[i].path, path) == 0) {
            g_files[i].opens++;
            g_dup_opens++;
            pthread_mutex_unlock(&g_lock);
            return;
        }
    }
    if (g_file_count < 128) {
        strncpy(g_files[g_file_count].path, path, sizeof(g_files[0].path) - 1);
        g_files[g_file_count].path[sizeof(g_files[0].path) - 1] = '\0';
        g_files[g_file_count].opens = 1;
        g_file_count++;
    }
    pthread_mutex_unlock(&g_lock);
}

static int hooked_open(const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    int fd = open(path, oflag, mode);
    if (fd >= 0 && (oflag & O_ACCMODE) == O_RDONLY) record_open(path, fd);
    return fd;
}
DYLD_INTERPOSE(hooked_open, open)

void kt_io_interpose_reset(void) {
    pthread_mutex_lock(&g_lock);
    g_open_count = 0;
    g_dup_opens = 0;
    g_file_count = 0;
    pthread_mutex_unlock(&g_lock);
}
void kt_io_interpose_set_enabled(bool e) {
    pthread_mutex_lock(&g_lock);
    g_enabled = e;
    pthread_mutex_unlock(&g_lock);
}
uint64_t kt_io_interpose_open_count(void) { return g_open_count; }
uint64_t kt_io_interpose_dup_opens(void) { return g_dup_opens; }
char *kt_io_interpose_summary(void) {
    pthread_mutex_lock(&g_lock);
    char *buf = malloc(4096);
    size_t pos = 0;
    buf[0] = '\0';
    for (int i = 0; i < g_file_count && pos < 3800; i++) {
        const char *base = strrchr(g_files[i].path, '/');
        base = base ? base + 1 : g_files[i].path;
        pos += (size_t)snprintf(buf + pos, 4096 - pos, "%s%s(x%u)", i ? ", " : "", base, g_files[i].opens);
    }
    pthread_mutex_unlock(&g_lock);
    return buf;
}
EOF

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
ARCH="$(uname -m)"
xcrun --sdk macosx clang -O2 -target "$ARCH-apple-ios15.0-macabi" -isysroot "$SDKROOT" \
    -dynamiclib "$BUILD_DIR/io_interpose.c" -o "$BUILD_DIR/libio_interpose.dylib"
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
    "$IOS_IME_DIR/Tests/PerfBudgetTests/main.swift" \
    -o "$BUILD_DIR/perf-budget-tests"

cp "$SOURCES/Resources/default-theme-light.json" \
   "$SOURCES/Resources/keytao_ios_ime.json" \
   "$SOURCES/Resources/keytao_icons.ttf" \
   "$SOURCES/Resources/keytao-logo.png" \
   "$BUILD_DIR/"

USER_DIR="$BUILD_DIR/userdata"
mkdir -p "$USER_DIR"
KEYTAO_IOS_USER_DATA_DIR="$USER_DIR" \
    KEYTAO_IO_FILTER_PREFIX="$BUILD_DIR" \
    DYLD_INSERT_LIBRARIES="$BUILD_DIR/libio_interpose.dylib" \
    "$BUILD_DIR/perf-budget-tests"
