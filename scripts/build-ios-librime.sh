#!/usr/bin/env bash
# Build a reusable iOS librime SDK and import it into vendor/librime/ios.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIBRIME_VERSION="${LIBRIME_VERSION:-$(source "$PROJECT_DIR/scripts/librime-versions.env"; printf '%s' "$LIBRIME_VERSION")}"
CHINESE_IME_LM_REF="$(source "$PROJECT_DIR/scripts/librime-versions.env"; printf '%s' "$CHINESE_IME_LM_REF")"
LIBRIME_OCTAGRAM_REF="$(source "$PROJECT_DIR/scripts/librime-versions.env"; printf '%s' "$LIBRIME_OCTAGRAM_REF")"
source "$PROJECT_DIR/scripts/prepare-ime-lm.sh"
CACHE_ROOT="${KEYTAO_IOS_LIBRIME_CACHE:-$PROJECT_DIR/.cache/ios-librime}"
BUILD_ROOT="${KEYTAO_IOS_LIBRIME_BUILD_ROOT:-$PROJECT_DIR/target/ios-librime-build}"
LIBRIME_URL="${KEYTAO_IOS_LIBRIME_URL:-https://github.com/rime/librime.git}"
LIBRIME_REF="${KEYTAO_IOS_LIBRIME_REF:-$LIBRIME_VERSION}"
LIBRIME_LUA_URL="${KEYTAO_IOS_LIBRIME_LUA_URL:-https://github.com/hchunhui/librime-lua.git}"
LIBRIME_LUA_REF="${KEYTAO_IOS_LIBRIME_LUA_REF:-${LIBRIME_LUA_REF:-$(source "$PROJECT_DIR/scripts/librime-versions.env"; printf '%s' "$LIBRIME_LUA_REF")}}"
LIBRIME_LUA_THIRDPARTY_REF="${KEYTAO_IOS_LIBRIME_LUA_THIRDPARTY_REF:-thirdparty}"
BOOST_VERSION="${KEYTAO_IOS_BOOST_VERSION:-1.84.0}"
CMAKE_VERSION="${KEYTAO_IOS_CMAKE_VERSION:-4.3.3}"
IOS_DEPLOYMENT_TARGET="${KEYTAO_IOS_DEPLOYMENT_TARGET:-15.0}"
TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)

usage() {
    cat <<EOF
Usage: $0 [options]

Options:
  --target TARGET       Build and import one iOS librime runtime.
  --all                 Build all iOS runtimes.
  --clean               Remove the target build directory before building.
  --no-import           Build the SDK but do not import it into vendor/librime/ios.
  -h, --help            Show this help.

Environment:
  KEYTAO_IOS_LIBRIME_REF        librime git ref. Defaults to LIBRIME_VERSION from librime-versions.env.
  KEYTAO_IOS_LIBRIME_LUA_REF    librime-lua git ref. Defaults to LIBRIME_LUA_REF from librime-versions.env.
  KEYTAO_IOS_BOOST_VERSION      Boost header version. Defaults to $BOOST_VERSION.
  KEYTAO_IOS_CMAKE_VERSION      Downloaded CMake version if cmake is missing.
  KEYTAO_IOS_DEPLOYMENT_TARGET  iOS deployment target. Defaults to $IOS_DEPLOYMENT_TARGET.

Targets:
  aarch64-apple-ios
  aarch64-apple-ios-sim
  x86_64-apple-ios
EOF
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

note() {
    echo "==> $*" >&2
}

target_to_runtime() {
    case "$1" in
        aarch64-apple-ios) echo "iphoneos-arm64" ;;
        aarch64-apple-ios-sim) echo "iphonesimulator-arm64" ;;
        x86_64-apple-ios) echo "iphonesimulator-x86_64" ;;
        *) die "unsupported iOS target: $1" ;;
    esac
}

target_to_sdk() {
    case "$1" in
        aarch64-apple-ios) echo "iphoneos" ;;
        aarch64-apple-ios-sim|x86_64-apple-ios) echo "iphonesimulator" ;;
        *) die "unsupported iOS target: $1" ;;
    esac
}

target_to_arch() {
    case "$1" in
        aarch64-apple-ios|aarch64-apple-ios-sim) echo "arm64" ;;
        x86_64-apple-ios) echo "x86_64" ;;
        *) die "unsupported iOS target: $1" ;;
    esac
}

download() {
    local url="$1"
    local destination="$2"
    local partial="$destination.part"
    mkdir -p "$(dirname "$destination")"
    if [ -f "$destination" ]; then
        return 0
    fi
    note "Downloading $url"
    curl --fail --location --retry 3 --retry-delay 2 --continue-at - "$url" -o "$partial"
    mv "$partial" "$destination"
}

ensure_cmake() {
    if command -v cmake >/dev/null 2>&1; then
        command -v cmake
        return 0
    fi

    local root="$CACHE_ROOT/cmake/$CMAKE_VERSION"
    local cmake_bin="$root/CMake.app/Contents/bin/cmake"
    if [ ! -x "$cmake_bin" ]; then
        local archive="$CACHE_ROOT/downloads/cmake-$CMAKE_VERSION-macos-universal.tar.gz"
        download "https://github.com/Kitware/CMake/releases/download/v$CMAKE_VERSION/cmake-$CMAKE_VERSION-macos-universal.tar.gz" "$archive"
        rm -rf "$root"
        mkdir -p "$root"
        tar -xzf "$archive" -C "$root" --strip-components=1
    fi
    printf '%s\n' "$cmake_bin"
}

prepare_librime_source() {
    local source_dir="$CACHE_ROOT/src/librime"
    if [ ! -d "$source_dir/.git" ]; then
        rm -rf "$source_dir"
        mkdir -p "$(dirname "$source_dir")"
        git clone "$LIBRIME_URL" "$source_dir" >&2
    fi
    git -C "$source_dir" fetch --depth 1 origin "$LIBRIME_REF" >&2
    git -C "$source_dir" checkout --detach FETCH_HEAD >&2
    git -C "$source_dir" submodule update --init --depth 1 \
        deps/leveldb \
        deps/marisa-trie \
        deps/opencc \
        deps/yaml-cpp >&2
    patch_opencc_for_ios "$source_dir/deps/opencc"
    ensure_librime_lua_plugin "$source_dir"
    local octagram="$source_dir/plugins/octagram"
    if [[ ! -d "$octagram/.git" ]]; then
        git init -q "$octagram"
        git -C "$octagram" remote add origin https://github.com/lotem/librime-octagram.git
    fi
    if [[ "$(git -C "$octagram" rev-parse --verify HEAD 2>/dev/null || true)" != "$LIBRIME_OCTAGRAM_REF" ]]; then
        git -C "$octagram" fetch --depth 1 origin "$LIBRIME_OCTAGRAM_REF" >&2
        git -C "$octagram" checkout --detach "$LIBRIME_OCTAGRAM_REF" >&2
    fi
    prepare_ime_lm "$CACHE_ROOT/src/chinese-ime-lm" "$source_dir"
    printf '%s\n' "$source_dir"
}

ensure_librime_lua_plugin() {
    local source_dir="$1"
    local plugin_dir="$source_dir/plugins/lua"

    if [ ! -d "$plugin_dir/.git" ]; then
        rm -rf "$plugin_dir"
        note "Checking out librime-lua into $plugin_dir"
        git clone --depth 1 "$LIBRIME_LUA_URL" "$plugin_dir" >&2
    fi
    git -C "$plugin_dir" fetch --depth 1 origin "$LIBRIME_LUA_REF" >&2
    git -C "$plugin_dir" checkout --detach FETCH_HEAD >&2

    if [ ! -f "$plugin_dir/thirdparty/lua5.4/lua.h" ]; then
        rm -rf "$plugin_dir/thirdparty"
        note "Checking out librime-lua thirdparty Lua sources"
        git clone --depth 1 --branch "$LIBRIME_LUA_THIRDPARTY_REF" "$LIBRIME_LUA_URL" "$plugin_dir/thirdparty" >&2
    fi
    patch_librime_lua_for_ios "$plugin_dir"
}

patch_librime_lua_for_ios() {
    local plugin_dir="$1"
    local cmake_lists="$plugin_dir/CMakeLists.txt"
    [ -f "$cmake_lists" ] || die "missing librime-lua CMakeLists: $cmake_lists"

    if ! grep -q "KEYTAO_IOS_LIBRIME_LUA_CMAKE_COMPAT" "$cmake_lists"; then
        perl -0pi -e 's/add_definitions\(-DLUA_COMPAT_5_3\)\n/add_definitions(-DLUA_COMPAT_5_3)\n# KEYTAO_IOS_LIBRIME_LUA_CMAKE_COMPAT: avoid unavailable system() in Lua oslib on iOS.\nif(CMAKE_SYSTEM_NAME MATCHES "iOS")\n  add_definitions(-DLUA_USE_IOS)\nendif()\n/' "$cmake_lists"
    fi
}

patch_opencc_for_ios() {
    local opencc_dir="$1"
    local src_cmake="$opencc_dir/src/CMakeLists.txt"
    local root_cmake="$opencc_dir/CMakeLists.txt"

    perl -0pi -e 's/^[ \t]*add_subdirectory\((tools|data|test)\)[ \t]*\r?\n//mg' \
        "$root_cmake" "$src_cmake"
    if grep -E 'add_subdirectory\((tools|data|test)\)' "$root_cmake" "$src_cmake"; then
        die "OpenCC host tools, data and tests must be disabled"
    fi
}

ensure_boost_source() {
    local boost_name="boost_${BOOST_VERSION//./_}"
    local root="$CACHE_ROOT/boost/$BOOST_VERSION"
    if [ ! -d "$root/$boost_name/boost" ]; then
        local archive="$CACHE_ROOT/downloads/$boost_name.tar.bz2"
        download "https://archives.boost.io/release/$BOOST_VERSION/source/$boost_name.tar.bz2" "$archive"
        rm -rf "$root"
        mkdir -p "$root"
        tar -xjf "$archive" -C "$root"
    fi
    printf '%s\n' "$root/$boost_name"
}

common_cmake_args() {
    local sdkroot="$1"
    local arch="$2"
    local prefix="$3"
    printf '%s\n' \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$sdkroot" \
        -DCMAKE_OSX_ARCHITECTURES="$arch" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IOS_DEPLOYMENT_TARGET" \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_PREFIX_PATH="$prefix" \
        -DCMAKE_LIBRARY_PATH="$prefix/lib" \
        -DCMAKE_INCLUDE_PATH="$prefix/include" \
        -DBUILD_SHARED_LIBS=OFF
}

build_cmake_project() {
    local cmake_bin="$1"
    local source_dir="$2"
    local build_dir="$3"
    shift 3
    rm -rf "$build_dir"
    "$cmake_bin" -S "$source_dir" -B "$build_dir" "$@"
    "$cmake_bin" --build "$build_dir" --target install --parallel "${KEYTAO_IOS_BUILD_JOBS:-$(sysctl -n hw.ncpu)}"
}

build_target() {
    local target="$1"
    local cmake_bin="$2"
    local source_dir="$3"
    local boost_source="$4"
    local sdk arch runtime sdkroot work prefix install_dir sdk_dir
    sdk="$(target_to_sdk "$target")"
    arch="$(target_to_arch "$target")"
    runtime="$(target_to_runtime "$target")"
    sdkroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
    work="$BUILD_ROOT/$runtime"
    prefix="$work/prefix"
    install_dir="$work/install"
    sdk_dir="$work/sdk"

    if [ "$CLEAN" = true ]; then
        rm -rf "$work"
    fi
    rm -rf "$sdk_dir"
    mkdir -p "$prefix/include" "$prefix/lib" "$install_dir" "$sdk_dir/lib"

    note "Preparing Boost for $runtime"
    # librime and its merged plugins use header-only Boost.
    cp -R "$boost_source/boost" "$prefix/include/"

    local -a common
    common=()
    while IFS= read -r arg; do
        common+=("$arg")
    done < <(common_cmake_args "$sdkroot" "$arch" "$prefix")

    note "Building iOS librime dependencies for $runtime"
    build_cmake_project "$cmake_bin" "$source_dir/deps/yaml-cpp" "$work/build/yaml-cpp" \
        "${common[@]}" \
        -DYAML_CPP_BUILD_CONTRIB=OFF \
        -DYAML_CPP_BUILD_TESTS=OFF \
        -DYAML_CPP_BUILD_TOOLS=OFF
    build_cmake_project "$cmake_bin" "$source_dir/deps/leveldb" "$work/build/leveldb" \
        "${common[@]}" \
        -DLEVELDB_BUILD_BENCHMARKS=OFF \
        -DLEVELDB_BUILD_TESTS=OFF \
        -DHAVE_CRC32C=OFF \
        -DHAVE_SNAPPY=OFF \
        -DHAVE_TCMALLOC=OFF \
        -DHAVE_ZSTD=OFF
    build_cmake_project "$cmake_bin" "$source_dir/deps/marisa-trie" "$work/build/marisa" \
        "${common[@]}" \
        -DBUILD_TESTING=OFF \
        -DENABLE_TOOLS=OFF
    build_cmake_project "$cmake_bin" "$source_dir/deps/opencc" "$work/build/opencc" \
        "${common[@]}" \
        -DCMAKE_CXX_FLAGS="-I$prefix/include" \
        -DLIBMARISA="$prefix/lib/libmarisa.a" \
        -DBUILD_DOCUMENTATION=OFF \
        -DBUILD_OPENCC_JIEBA_PLUGIN=OFF \
        -DBUILD_PYTHON=OFF \
        -DENABLE_GTEST=OFF \
        -DENABLE_BENCHMARK=OFF \
        -DUSE_SYSTEM_MARISA=ON

    note "Building librime for $runtime"
    rustup target add "$target"
    build_ime_lm_ffi "$CACHE_ROOT/src/chinese-ime-lm" "$target" "$BUILD_ROOT/ime-lm-cargo"
    local ffi="$BUILD_ROOT/ime-lm-cargo/$target/release/libchinese_ime_lm_ffi.a"
    rm -rf "$work/build/librime" "$install_dir"
    # librime looks for a Boost CMake package first; CMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY keeps
    # package search inside $prefix without hiding host build programs (make, ninja).
    "$cmake_bin" -S "$source_dir" -B "$work/build/librime" \
        "${common[@]}" \
        -DCMAKE_INSTALL_PREFIX="$install_dir" \
        -DCIMELM_FFI_LIBRARY="$ffi" \
        -DCIMELM_FFI_INCLUDE_DIR="$CACHE_ROOT/src/chinese-ime-lm/reference/ffi/include" \
        -DCMAKE_FIND_ROOT_PATH="$prefix" \
        -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY \
        -DBoost_ROOT="$prefix" \
        -DBoost_INCLUDE_DIR="$prefix/include" \
        -DBoost_INCLUDE_DIRS="$prefix/include" \
        -DBOOST_ROOT="$prefix" \
        -DBOOST_INCLUDEDIR="$prefix/include" \
        -DYamlCpp_INCLUDE_PATH="$prefix/include" \
        -DYamlCpp_NEW_API="$prefix/include" \
        -DYamlCpp_LIBRARY="$prefix/lib/libyaml-cpp.a" \
        -DLevelDb_INCLUDE_PATH="$prefix/include" \
        -DLevelDb_LIBRARY="$prefix/lib/libleveldb.a" \
        -DMarisa_INCLUDE_PATH="$prefix/include" \
        -DMarisa_LIBRARY="$prefix/lib/libmarisa.a" \
        -DOpencc_INCLUDE_PATH="$prefix/include" \
        -DOpencc_LIBRARY="$prefix/lib/libopencc.a" \
        -DBUILD_STATIC=ON \
        -DBUILD_SHARED_LIBS=OFF \
        -DBUILD_MERGED_PLUGINS=ON \
        -DENABLE_EXTERNAL_PLUGINS=OFF \
        -DBUILD_TEST=OFF \
        -DBUILD_TOOLS=OFF \
        -DBUILD_SAMPLE=OFF \
        -DBUILD_DATA=OFF
    "$cmake_bin" --build "$work/build/librime" --target install --parallel "${KEYTAO_IOS_BUILD_JOBS:-$(sysctl -n hw.ncpu)}"

    [ -f "$install_dir/lib/librime.a" ] || die "missing built librime archive: $install_dir/lib/librime.a"
    local symbols
    symbols="$(xcrun nm -jU "$install_dir/lib/librime.a")"
    grep -Fxq '__Z28rime_require_module_octagramv' <<<"$symbols" || die "missing merged Octagram module for $target"
    mkdir -p "$sdk_dir/include" "$sdk_dir/lib" "$sdk_dir/rime-data"
    cp "$install_dir/include"/rime*.h "$sdk_dir/include/"
    cp "$install_dir/lib/librime.a" "$sdk_dir/lib/librime.a"
    cp "$ffi" "$sdk_dir/lib/libchinese_ime_lm_ffi.a"
    for static_lib in \
        libleveldb.a \
        libmarisa.a \
        libopencc.a \
        libyaml-cpp.a
    do
        cp "$prefix/lib/$static_lib" "$sdk_dir/lib/$static_lib"
    done

    if [ -d "$PROJECT_DIR/vendor/librime/macos-universal/rime-data" ]; then
        cp -R "$PROJECT_DIR/vendor/librime/macos-universal/rime-data"/. "$sdk_dir/rime-data/"
    else
        "$PROJECT_DIR/scripts/fetch-librime.sh" --platform ios --destination "$work/rime-data-bootstrap" >/dev/null
        cp -R "$work/rime-data-bootstrap/rime-data"/. "$sdk_dir/rime-data/"
    fi

    cat > "$sdk_dir/librime-release.txt" <<EOF
version=source-$LIBRIME_REF
target=$target
runtime=$runtime
arch=$arch
source=$LIBRIME_URL
boost_version=$BOOST_VERSION
production=true
EOF

    lipo -info "$sdk_dir/lib/librime.a"
    note "Built iOS librime SDK: $sdk_dir"
    if [ "$IMPORT_SDK" = true ]; then
        "$PROJECT_DIR/scripts/ios-librime-runtime.sh" import-sdk --target "$target" --source "$sdk_dir"
    fi
}

CLEAN=false
IMPORT_SDK=true
target=""
all_targets=false

while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            target="${2:-}"
            [ -n "$target" ] || die "--target requires a value"
            shift 2
            ;;
        --all)
            all_targets=true
            shift
            ;;
        --clean)
            CLEAN=true
            shift
            ;;
        --no-import)
            IMPORT_SDK=false
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "unknown option: $1"
            ;;
    esac
done

if ! command -v xcrun >/dev/null 2>&1; then
    die "xcrun is required to build iOS librime"
fi

if [ "$LIBRIME_REF" = latest ]; then
    LIBRIME_REF="$(curl -fsSL --retry 3 -H "User-Agent: keytao-ios-librime" \
        https://api.github.com/repos/rime/librime/releases/latest | \
        python3 -c 'import json, sys
release = json.load(sys.stdin)
if release.get("prerelease") or release.get("draft") or release.get("tag_name") in (None, "", "latest"):
    sys.exit("expected a stable librime release")
print(release["tag_name"])')"
fi

selected_targets=()
if [ "$all_targets" = true ]; then
    selected_targets=("${TARGETS[@]}")
elif [ -n "$target" ]; then
    selected_targets=("$target")
else
    selected_targets=(aarch64-apple-ios)
fi

cmake_bin="$(ensure_cmake)"
source_dir="$(prepare_librime_source)"
boost_source="$(ensure_boost_source)"

for selected in "${selected_targets[@]}"; do
    build_target "$selected" "$cmake_bin" "$source_dir" "$boost_source"
done
