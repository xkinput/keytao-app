#!/usr/bin/env bash
set -euo pipefail

IME_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="$(cd "$IME_DIR/../.." && pwd)"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

SWIFTC="swiftc"
if command -v xcrun >/dev/null 2>&1; then
    SWIFTC="xcrun swiftc"
fi

VENDOR_DIR="$WORKSPACE_DIR/vendor/librime/macos-universal"
if { [ -z "${RIME_INCLUDE_DIR:-}" ] || [ -z "${RIME_LIB_DIR:-}" ]; } && [ -f "$VENDOR_DIR/env.sh" ]; then
    # shellcheck disable=SC1090
    source "$VENDOR_DIR/env.sh"
fi
if [ -z "${RIME_INCLUDE_DIR:-}" ] || [ -z "${RIME_LIB_DIR:-}" ]; then
    for prefix in "${RIME_PREFIX:-}" "$VENDOR_DIR" "/opt/homebrew/opt/librime" "/usr/local/opt/librime"; do
        [ -n "$prefix" ] || continue
        if [ -f "$prefix/include/rime_api.h" ] && compgen -G "$prefix/lib/librime*.dylib" >/dev/null; then
            export RIME_INCLUDE_DIR="${RIME_INCLUDE_DIR:-$prefix/include}"
            export RIME_LIB_DIR="${RIME_LIB_DIR:-$prefix/lib}"
            break
        fi
    done
fi
if [ ! -f "${RIME_INCLUDE_DIR:-}/rime_api.h" ] || ! compgen -G "${RIME_LIB_DIR:-}/librime*.dylib" >/dev/null; then
    echo "ERROR: librime development files were not found." >&2
    exit 1
fi
export BINDGEN_EXTRA_CLANG_ARGS="${BINDGEN_EXTRA_CLANG_ARGS:-} -I$RIME_INCLUDE_DIR"

CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$WORKSPACE_DIR/target}"
FFI_LIB_DIR="${KEYTAO_CORE_FFI_DIR:-$CARGO_TARGET_DIR/debug}"
FFI_DYLIB="$FFI_LIB_DIR/libkeytao_core_ffi.dylib"

if [ ! -f "$FFI_DYLIB" ]; then
    touch "$WORKSPACE_DIR/crates/keytao-core-ffi/src/lib.rs" 2>/dev/null || true
    cargo build --manifest-path "$WORKSPACE_DIR/Cargo.toml" \
        -p keytao-core-ffi \
        --target-dir "$CARGO_TARGET_DIR"
fi

HEADER_DIR="$BUILD_DIR/CKeytaoCore"
mkdir -p "$HEADER_DIR"
cp "$WORKSPACE_DIR/crates/keytao-core-ffi/include/keytao_core.h" "$HEADER_DIR/"
cat > "$HEADER_DIR/module.modulemap" << 'MMEOF'
module CKeytaoCore [system] {
  header "keytao_core.h"
  link "keytao_core_ffi"
  export *
}
MMEOF

xcrun clang -fobjc-arc -fobjc-arc-exceptions -g -c \
    "$IME_DIR/Sources/KeyTaoIME/VoiceObjCBridge.m" \
    -o "$BUILD_DIR/VoiceObjCBridge.o"

SOURCES=()
for f in "$IME_DIR"/Sources/KeyTaoIME/*.swift; do
    base="${f##*/}"
    if [ "$base" != "main.swift" ]; then
        SOURCES+=("$f")
    fi
done

# shellcheck disable=SC2086
$SWIFTC \
    -DDEBUG \
    -module-cache-path "$BUILD_DIR/module-cache" \
    -framework Cocoa \
    -framework InputMethodKit \
    -framework Carbon \
    -framework ApplicationServices \
    -framework QuartzCore \
    -I "$HEADER_DIR" \
    -L "$FFI_LIB_DIR" \
    -lkeytao_core_ffi \
    -Xlinker -rpath -Xlinker "$FFI_LIB_DIR" \
    -Xlinker -rpath -Xlinker "$RIME_LIB_DIR" \
    -o "$BUILD_DIR/session-eviction-reentrant-tests" \
    "$BUILD_DIR/VoiceObjCBridge.o" \
    "${SOURCES[@]}" \
    "$IME_DIR/Tests/SessionEvictionReentrantTests/main.swift"

TEST_HOME="$BUILD_DIR/home"
USER_DIR="$TEST_HOME/Library/keytao"
PKG_DIR="$USER_DIR/runtime/builtin/keytao"
SHARED_DIR="$TEST_HOME/shared"
mkdir -p "$PKG_DIR" "$SHARED_DIR"

cat > "$PKG_DIR/default.yaml" << 'EOF'
config_version: '1'
schema_list:
  - schema: keytao
ascii_composer:
  good_old_caps_lock: false
  switch_key:
    Shift_L: commit_code
EOF

cat > "$PKG_DIR/default.custom.yaml" << 'EOF'
patch:
  schema_list:
    - schema: keytao
EOF

cat > "$PKG_DIR/keytao.schema.yaml" << 'EOF'
schema:
  schema_id: keytao
  name: KeyTao
  version: '1'
switches:
  - name: ascii_mode
    reset: 0
    states: [中文, 英文]
engine:
  processors:
    - ascii_composer
    - recognizer
    - key_binder
    - speller
    - punctuator
    - selector
    - navigator
    - express_editor
  segmentors:
    - ascii_segmentor
    - matcher
    - abc_segmentor
    - punct_segmentor
    - fallback_segmentor
  translators:
    - table_translator
    - history_translator
history:
  input: z
  size: 1
  initial_quality: 1000
ascii_composer:
  __include: default:/ascii_composer
speller:
  alphabet: 'abcdefghijklmnopqrstuvwxyz'
  initials: 'abcdefghijklmnopqrstuvwxyz'
translator:
  dictionary: keytao.extended
  enable_user_dict: false
EOF

cat > "$PKG_DIR/keytao.extended.dict.yaml" << 'EOF'
---
name: keytao.extended
version: '1'
sort: original
use_preset_vocabulary: false
...
法	f
中文	zw
EOF

cp "$PKG_DIR/default.yaml" "$SHARED_DIR/default.yaml"
printf '{"version":1,"runtime_package":"builtin/keytao"}' > "$USER_DIR/runtime/.keytao-migration.json"

HOME="$TEST_HOME" \
KEYTAO_RIME_USER_DATA_DIR="$USER_DIR" \
KEYTAO_RIME_SHARED_DATA_DIR="$SHARED_DIR" \
KEYTAO_IME_THEME_PATH="$TEST_HOME/theme.yaml" \
DYLD_LIBRARY_PATH="$FFI_LIB_DIR:$RIME_LIB_DIR" \
    "$BUILD_DIR/session-eviction-reentrant-tests" --deploy >/dev/null

cp "$PKG_DIR/keytao.schema.yaml" "$USER_DIR/keytao.schema.yaml"

HOME="$TEST_HOME" \
KEYTAO_RIME_USER_DATA_DIR="$USER_DIR" \
KEYTAO_RIME_SHARED_DATA_DIR="$SHARED_DIR" \
KEYTAO_IME_THEME_PATH="$TEST_HOME/theme.yaml" \
DYLD_LIBRARY_PATH="$FFI_LIB_DIR:$RIME_LIB_DIR" \
    "$BUILD_DIR/session-eviction-reentrant-tests"
