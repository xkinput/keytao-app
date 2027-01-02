# `librime-sys`

Rust FFI bindings to `librime` (derived from `bczhc/librime-sys`), wired into this repository via `[patch.crates-io]` in the root `Cargo.toml` (not a workspace member).

`build.rs` generates bindings with `bindgen` from the librime headers (rime_api.h and rime_levers_api.h in `RIME_INCLUDE_DIR`) plus `include/keycodes.h` and `include/modifiers.h`, and `src/lib.rs` exports the `rime_struct!` helper macro.

## Build environment variables

- `RIME_INCLUDE_DIR` / `RIME_LIB_DIR`: header and library directories (default `/usr/include` and `/usr/lib`).
- `BINDGEN_EXTRA_CLANG_ARGS`: extra whitespace-separated Clang flags passed to `bindgen`.
- `KEYTAO_ANDROID_RIME_ROOT` / `KEYTAO_IOS_RIME_ROOT`: override the default `vendor/librime/android/<abi>` and `vendor/librime/ios/<runtime>` lookup on Android and iOS targets.
- `KEYTAO_RIME_LINK_KIND` / `KEYTAO_RIME_LIB_NAME`: link mode (`static` or `dylib`; defaults to `static` on iOS when `librime.a` is present, otherwise `dylib`) and library name (default `rime`). iOS static builds also link `leveldb`, `marisa`, `opencc`, `yaml-cpp`, and `c++`.

## License

Dual-licensed under [MIT](LICENSE.MIT) OR [Apache-2.0](LICENSE.Apache-2.0). Upstream `librime` is licensed under BSD-3-Clause ([LICENSE-librime](LICENSE-librime)).
