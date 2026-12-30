#!/usr/bin/env bash
set -euo pipefail

IOS_IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCES="$IOS_IME_DIR/Sources/KeyTaoIOSIME"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

FIXTURES_DIR="${KEYTAO_IOS_PERF_FIXTURES:-/tmp/ios-perf-fixtures}"
if [ ! -d "$FIXTURES_DIR/themes" ] || [ ! -f "$FIXTURES_DIR/keyboards/keytao_qwerty26.json" ]; then
    echo "Generating theme and keyboard fixtures into $FIXTURES_DIR..." >&2
    DUMPER="$BUILD_DIR/dumper"
    mkdir -p "$DUMPER/src" "$FIXTURES_DIR/themes" "$FIXTURES_DIR/keyboards"
    cat > "$DUMPER/Cargo.toml" <<EOF
[package]
name = "fixture-dumper"
version = "0.1.0"
edition = "2021"
[dependencies]
keytao-theme = { path = "$IOS_IME_DIR/../keytao-theme" }
[workspace]
EOF
    cat > "$DUMPER/src/main.rs" <<'EOF'
use keytao_theme::{
    keyboard_store, resolve_keyboard_from_paths, resolve_theme_from_paths_with_system_scheme,
    resolved_keyboard_json, resolved_theme_json, source::{parse_theme_source_json, resolve_theme_source},
    theme_store, EffectiveColorScheme,
};
use std::path::PathBuf;

fn main() {
    let out = PathBuf::from(std::env::args().nth(1).unwrap());
    let tmp = out.join("_work");
    std::fs::create_dir_all(&tmp).unwrap();
    let theme_path = tmp.join("theme.yaml");
    let kb_path = tmp.join("keyboard.yaml");
    let ids = [
        "keytao.blank", "keytao.peach", "keytao.phosphor", "keytao.flow",
        "keytao.keycap", "keytao.ridge", "keytao.sky", "keytao.leaves",
        "keytao.material-you", "keytao.liquid-glass", "keytao.macos",
        "keytao.windows", "keytao.gnome",
    ];
    for id in ids {
        let applied = theme_store::apply_theme(&theme_path, id).is_ok();
        for (scheme_name, scheme) in [("light", EffectiveColorScheme::Light), ("dark", EffectiveColorScheme::Dark)] {
            let resolved = if applied {
                resolve_theme_from_paths_with_system_scheme(None, Some(&theme_path), scheme)
            } else {
                let src = parse_theme_source_json(
                    r#"{"version":3,"meta":{"id":"keytao.material-you","name":"Material You","appearance":"both"}}"#
                ).unwrap();
                resolve_theme_source(&src, scheme)
            };
            let json = resolved_theme_json(&resolved).unwrap();
            let fname = format!("{}-{}.json", id.replace('.', "_"), scheme_name);
            std::fs::write(out.join("themes").join(fname), json).unwrap();
        }
    }
    keyboard_store::apply_keyboard(&kb_path, "keytao.qwerty26").unwrap();
    let kb = resolve_keyboard_from_paths(None, Some(&kb_path)).unwrap();
    let json = resolved_keyboard_json(&kb).unwrap();
    std::fs::write(out.join("keyboards/keytao_qwerty26.json"), json).unwrap();
    std::fs::remove_dir_all(&tmp).unwrap();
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
    '#include <stdio.h>',
    '#include <stdatomic.h>',
    '#include <mach/mach.h>',
    '#include <pthread.h>',
    '#include <dlfcn.h>',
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
    'void kt_io_reset(void) { void (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_reset"); if (f) f(); }',
    'void kt_io_set_enabled(bool e) { void (*f)(bool) = dlsym(RTLD_DEFAULT, "kt_io_interpose_set_enabled"); if (f) f(e); }',
    'uint64_t kt_io_open_count(void) { uint64_t (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_open_count"); return f ? f() : 0; }',
    'uint64_t kt_io_read_bytes(void) { uint64_t (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_read_bytes"); return f ? f() : 0; }',
    'uint64_t kt_io_dup_opens(void) { uint64_t (*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_dup_opens"); return f ? f() : 0; }',
    'char *kt_io_summary(void) { char *(*f)(void) = dlsym(RTLD_DEFAULT, "kt_io_interpose_summary"); return f ? f() : strdup(""); }',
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
    'keytao_session_reset_json',
    'keytao_session_set_ascii_mode_json',
    'keytao_session_set_input_policy_json',
    'keytao_session_raw_input',
    'keytao_session_candidates_json',
    'keytao_engine_enabled_at',
    'keytao_set_prediction_callback',
    'keytao_schema_availability_json',
    'keytao_isolated_schema_state_at',
    'keytao_engine_capabilities',
    'keytao_session_capabilities',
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

cat > "$BUILD_DIR/io_interpose.c" <<'EOF'
#include <fcntl.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <pthread.h>
#include <sys/stat.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_##_replacee \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&_replacement, (const void *)(unsigned long)&_replacee };

static pthread_mutex_t io_lock = PTHREAD_MUTEX_INITIALIZER;
static bool io_enabled = false;
static uint64_t io_opens = 0;
static uint64_t io_dups = 0;
static uint64_t io_bytes = 0;
#define MAX_TRACKED 256
static char tracked_paths[MAX_TRACKED][512];
static uint32_t tracked_counts[MAX_TRACKED];
static uint64_t tracked_sizes[MAX_TRACKED];
static int tracked_len = 0;
static const char *filter_prefix = NULL;

static void record_open(const char *path, int fd) {
    if (!io_enabled || !path || fd < 0) return;
    if (!filter_prefix) filter_prefix = getenv("KEYTAO_IO_FILTER_PREFIX");
    // Only count user-data or bundle resource files (ignore /System/Library etc.)
    bool interesting = (strstr(path, "keytao") != NULL || strstr(path, "default-theme") != NULL ||
                        strstr(path, "user-data") != NULL || strstr(path, "config.json") != NULL ||
                        strstr(path, "theme.yaml") != NULL || strstr(path, "keyboard.yaml") != NULL ||
                        strstr(path, "history.json") != NULL || strstr(path, ".keytao-") != NULL);
    if (filter_prefix && strstr(path, filter_prefix) != NULL) interesting = true;
    if (!interesting) return;
    struct stat st;
    uint64_t sz = 0;
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        sz = (uint64_t)st.st_size;
    } else {
        return; // skip directory opens
    }
    pthread_mutex_lock(&io_lock);
    io_opens++;
    io_bytes += sz;
    int found = -1;
    for (int i = 0; i < tracked_len; i++) {
        if (strcmp(tracked_paths[i], path) == 0) { found = i; break; }
    }
    if (found >= 0) {
        tracked_counts[found]++;
        io_dups++;
    } else if (tracked_len < MAX_TRACKED) {
        strncpy(tracked_paths[tracked_len], path, 511);
        tracked_paths[tracked_len][511] = '\0';
        tracked_counts[tracked_len] = 1;
        tracked_sizes[tracked_len] = sz;
        tracked_len++;
    }
    pthread_mutex_unlock(&io_lock);
}

static int my_open(const char *path, int oflag, ...) {
    mode_t mode = 0;
    if (oflag & O_CREAT) {
        va_list ap; va_start(ap, oflag); mode = (mode_t)va_arg(ap, int); va_end(ap);
    }
    int fd = open(path, oflag, mode);
    if ((oflag & O_ACCMODE) == O_RDONLY) record_open(path, fd);
    return fd;
}
DYLD_INTERPOSE(my_open, open)

void kt_io_interpose_reset(void) {
    pthread_mutex_lock(&io_lock);
    io_opens = 0; io_dups = 0; io_bytes = 0; tracked_len = 0;
    pthread_mutex_unlock(&io_lock);
}
void kt_io_interpose_set_enabled(bool e) {
    pthread_mutex_lock(&io_lock);
    io_enabled = e;
    pthread_mutex_unlock(&io_lock);
}
uint64_t kt_io_interpose_open_count(void) { return io_opens; }
uint64_t kt_io_interpose_read_bytes(void) { return io_bytes; }
uint64_t kt_io_interpose_dup_opens(void) { return io_dups; }
char *kt_io_interpose_summary(void) {
    pthread_mutex_lock(&io_lock);
    char *buf = (char *)calloc(1, 8192);
    size_t pos = 0;
    for (int i = 0; i < tracked_len && pos < 7900; i++) {
        const char *base = strrchr(tracked_paths[i], '/');
        base = base ? base + 1 : tracked_paths[i];
        pos += (size_t)snprintf(buf + pos, 8192 - pos, "%s%s(x%u,%lluB)",
                                i > 0 ? ", " : "", base, tracked_counts[i], tracked_sizes[i]);
    }
    pthread_mutex_unlock(&io_lock);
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
    "$IOS_IME_DIR/Tests/PerfTests/main.swift" \
    -o "$BUILD_DIR/perf-tests"

cp "$SOURCES/Resources/default-theme-light.json" \
   "$SOURCES/Resources/keytao_ios_ime.json" \
   "$SOURCES/Resources/keytao_icons.ttf" \
   "$SOURCES/Resources/keytao-logo.png" \
   "$BUILD_DIR/"

REAL_RESOLVE=0
PASS_ARGS=()
for arg in "$@"; do
    if [ "$arg" = "--real-resolve" ]; then
        REAL_RESOLVE=1
    else
        PASS_ARGS+=("$arg")
    fi
done
set -- "${PASS_ARGS[@]+"${PASS_ARGS[@]}"}"

REAL_RESOLVE_DYLIB=""
if [ "$REAL_RESOLVE" -eq 1 ]; then
    RR_CRATE="$BUILD_DIR/real-resolve"
    mkdir -p "$RR_CRATE/src"
    cat > "$RR_CRATE/Cargo.toml" <<EOF
[package]
name = "keytao-real-resolve"
version = "0.1.0"
edition = "2021"
[lib]
crate-type = ["cdylib"]
[dependencies]
keytao-theme = { path = "$IOS_IME_DIR/../keytao-theme" }
[workspace]
EOF
    cat > "$RR_CRATE/src/lib.rs" <<'EOF'
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::PathBuf;
use keytao_theme::{
    resolve_keyboard_from_paths, resolve_theme_from_paths, resolve_theme_from_paths_with_system_scheme,
    resolved_keyboard_json, resolved_theme_json, EffectiveColorScheme,
};

fn opt_path(p: *const c_char) -> Option<PathBuf> {
    if p.is_null() { return None; }
    let s = unsafe { CStr::from_ptr(p) }.to_str().ok()?.trim();
    if s.is_empty() { None } else { Some(PathBuf::from(s)) }
}

#[no_mangle]
pub extern "C" fn kt_real_resolve_theme_json_with_system_scheme(
    default_path: *const c_char,
    user_path: *const c_char,
    scheme: *const c_char,
) -> *mut c_char {
    let dp = opt_path(default_path);
    let up = opt_path(user_path);
    let eff = if scheme.is_null() { None } else {
        match unsafe { CStr::from_ptr(scheme) }.to_str().ok() {
            Some("dark") => Some(EffectiveColorScheme::Dark),
            Some("light") => Some(EffectiveColorScheme::Light),
            _ => None,
        }
    };
    let theme = match eff {
        Some(s) => resolve_theme_from_paths_with_system_scheme(dp.as_deref(), up.as_deref(), s),
        None => resolve_theme_from_paths(dp.as_deref(), up.as_deref()),
    };
    resolved_theme_json(&theme).ok().and_then(|j| CString::new(j).ok()).map_or(std::ptr::null_mut(), CString::into_raw)
}

#[no_mangle]
pub extern "C" fn kt_real_resolve_keyboard_json(
    default_path: *const c_char,
    user_path: *const c_char,
) -> *mut c_char {
    let dp = opt_path(default_path);
    let up = opt_path(user_path);
    let Ok(kb) = resolve_keyboard_from_paths(dp.as_deref(), up.as_deref()) else {
        return std::ptr::null_mut();
    };
    resolved_keyboard_json(&kb).ok().and_then(|j| CString::new(j).ok()).map_or(std::ptr::null_mut(), CString::into_raw)
}

#[no_mangle]
pub extern "C" fn kt_real_free_string(p: *mut c_char) {
    if !p.is_null() { unsafe { drop(CString::from_raw(p)); } }
}
EOF
    cargo build --release --quiet --manifest-path "$RR_CRATE/Cargo.toml"
    REAL_RESOLVE_DYLIB="$RR_CRATE/target/release/libkeytao_real_resolve.dylib"
fi

if [ "${1:-}" = "--bench-and-save-golden" ]; then
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_IO_FILTER_PREFIX="$BUILD_DIR" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
    DYLD_INSERT_LIBRARIES="$BUILD_DIR/libio_interpose.dylib" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR"
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --memory-only
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --save-golden "$2"
elif [ "${1:-}" = "--bench-and-verify-pixels" ]; then
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_IO_FILTER_PREFIX="$BUILD_DIR" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
    DYLD_INSERT_LIBRARIES="$BUILD_DIR/libio_interpose.dylib" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR"
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --memory-only
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --verify-pixels
elif [ "${1:-}" = "--bench-and-verify-golden" ]; then
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_IO_FILTER_PREFIX="$BUILD_DIR" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
    DYLD_INSERT_LIBRARIES="$BUILD_DIR/libio_interpose.dylib" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR"
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --memory-only
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --verify-golden "$2"
else
    KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
    KEYTAO_IO_FILTER_PREFIX="$BUILD_DIR" \
    KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
    DYLD_INSERT_LIBRARIES="$BUILD_DIR/libio_interpose.dylib" \
        "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" "$@"
    if [ "$#" -eq 0 ]; then
        KEYTAO_IOS_USER_DATA_DIR="$BUILD_DIR/user-data" \
        KEYTAO_REAL_RESOLVE_DYLIB="$REAL_RESOLVE_DYLIB" \
            "$BUILD_DIR/perf-tests" "$FIXTURES_DIR" --memory-only
    fi
fi
