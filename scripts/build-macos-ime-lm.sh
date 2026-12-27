#!/usr/bin/env bash
# Compile the plugin against the same librime tag and Boost headers as the SDK.
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
source "$scripts/librime-versions.env"
source "$scripts/prepare-ime-lm.sh"
version="${1:?expected the librime SDK version}"
library="${2:?expected the librime library directory}/librime.1.dylib"
if [[ "$version" == latest ]]; then
    version="$(sed -n 's/^version=//p' "$2/../librime-release.txt")"
    [[ -n "$version" && "$version" != latest ]] || { echo "Missing concrete macOS SDK release tag" >&2; exit 1; }
fi
output="${3:?expected the output dylib path}"
work="${KEYTAO_IME_LM_BUILD_DIR:-$scripts/../target/ime-lm-macos}"
source_dir="$work/chinese-ime-lm"
headers="${KEYTAO_LIBRIME_SOURCE:-$work/librime-$version}"
mkdir -p "$work/config/rime" "$(dirname "$output")"
if [[ ! -d "$headers/src/rime" ]]; then
    # A restored CI cache can leave a partial checkout behind.
    [[ -n "${KEYTAO_LIBRIME_SOURCE:-}" ]] || rm -rf "$headers"
    git clone --depth 1 --branch "$version" https://github.com/rime/librime.git "$headers"
fi
boost="${KEYTAO_IME_LM_BOOST_INCLUDE:-$headers/deps/boost}"
if [[ ! -f "$boost/boost/version.hpp" ]]; then
    bash "$headers/install-boost.sh" --download
fi
prepare_ime_lm "$source_dir" ""
# The standalone plugin uses the SDK's C++ API without logging of its own.
printf '#pragma once\n' > "$work/config/rime/build_config.h"
plugin="$source_dir/integrations/rime/src"
binaries=()
for arch in $(lipo -archs "$library"); do
    case "$arch" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "Unsupported Rime SDK architecture: $arch" >&2; exit 1 ;;
    esac
    rustup target add "$target"
    build_ime_lm_ffi "$source_dir" "$target" "$work/cargo"
    binary="$work/librime-ime-lm-$arch.dylib"
    xcrun clang++ -std=c++17 -O2 -dynamiclib -arch "$arch" -mmacosx-version-min=11.0 \
        -I"$headers/src" -I"$work/config" -I"$boost" -I"$source_dir/reference/ffi/include" \
        "$plugin/ime_lm_filter.cc" "$plugin/ime_lm_module.cc" \
        "$work/cargo/$target/release/libchinese_ime_lm_ffi.a" "$library" \
        -Wl,-dead_strip -Wl,-install_name,@rpath/rime-plugins/librime-ime-lm.dylib -o "$binary"
    binaries+=("$binary")
done
lipo -create "${binaries[@]}" -output "$output"
codesign --force --sign - --timestamp=none "$output"
