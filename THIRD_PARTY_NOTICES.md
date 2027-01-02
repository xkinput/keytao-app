# Third-party notices

## librime and bundled runtime libraries

KeyTao bundles [librime](https://github.com/rime/librime) (pinned in
`scripts/librime-versions.env`) together with its plugins and C/C++ runtime
dependencies, and ships their license texts in `flutter_app/assets/licenses/`:

- **librime**: [BSD-3-Clause](flutter_app/assets/licenses/librime-LICENSE.txt)
  (also in [crates/librime-sys/LICENSE-librime](crates/librime-sys/LICENSE-librime)).
  The Rust FFI crate (`crates/librime-sys`, derived from
  [bczhc/librime-sys](https://github.com/bczhc/librime-sys)) is dual-licensed
  under [MIT](crates/librime-sys/LICENSE.MIT) OR
  [Apache-2.0](crates/librime-sys/LICENSE.Apache-2.0).
- **librime-lua**: [BSD-3-Clause](flutter_app/assets/licenses/librime-lua-LICENSE.txt),
  with bundled **Lua** licensed under [MIT](flutter_app/assets/licenses/lua-LICENSE.txt).
- **librime-octagram**: [BSD-3-Clause](flutter_app/assets/licenses/librime-octagram-LICENSE.txt),
  source pin in [librime-octagram-SOURCE.txt](flutter_app/assets/licenses/librime-octagram-SOURCE.txt).
- **librime-predict** (Android): [BSD-3-Clause](flutter_app/assets/licenses/librime-predict-LICENSE.txt).
- **OpenCC** (library and conversion data): [Apache-2.0](flutter_app/assets/licenses/opencc-LICENSE.txt).
- **LevelDB**: [BSD-3-Clause](flutter_app/assets/licenses/leveldb-LICENSE.txt).
- **marisa-trie**: [BSD-2-Clause OR LGPL-2.1-or-later](flutter_app/assets/licenses/marisa-trie-LICENSE.txt).
- **yaml-cpp**: [MIT](flutter_app/assets/licenses/yaml-cpp-LICENSE.txt).

## Flutter and Tabler Icons

- **Flutter**: [BSD-3-Clause](flutter_app/assets/licenses/flutter-LICENSE.txt).
  Dart/Flutter package licenses are also collected into the in-app license viewer.
- **Tabler Icons** (`@tabler/icons-webfont` 3.55.0): subsetted into
  `flutter_app/assets/fonts/keytao_icons.ttf` via `scripts/build-icon-font.py`,
  licensed under [MIT](flutter_app/assets/licenses/tabler-icons-LICENSE.txt).

## YY-Thunks (Windows builds)

Windows release binaries link `YY_Thunks_for_Win7.obj` from
[Chuyu-Team/YY-Thunks](https://github.com/Chuyu-Team/YY-Thunks) (pinned to
`v1.2.3` in `scripts/fetch-yy-thunks.ps1`), licensed under MIT, for Windows 7
API compatibility.

## chinese-ime-lm

KeyTao integrates the Rime filter and reference inference library at
[revision 0b36d3f](https://github.com/metasequoiaime/chinese-ime-lm/tree/0b36d3fcdf524fc3388e7713839ec4530ad1304e).
Both are licensed under [Apache License 2.0](flutter_app/assets/licenses/chinese-ime-lm-LICENSE.txt).
The optional sentence model retains its original safetensors metadata, including
dataset attribution. The [upstream notice](flutter_app/assets/licenses/chinese-ime-lm-NOTICE.txt)
ships in the app.

## Unicode CLDR data

- `crates/keytao-theme/resources/emoji-keywords-zh.json` is derived from the
  Chinese (`zh`) and English (`en`) annotations and derived annotations in
  Unicode CLDR 49.0.0, restricted to the emoji offered in
  `crates/keytao-theme/default-keyboard.yaml`. Keywords include the CLDR
  text-to-speech names, plus everyday words written for KeyTao (`EXTRA_ZH` in
  the script below).
  Source: [unicode-org/cldr-json, revision 7d2b9cb11cec08f4d333ad73209deb3df0711c3b](https://github.com/unicode-org/cldr-json/tree/7d2b9cb11cec08f4d333ad73209deb3df0711c3b)
  ([zh annotations](https://github.com/unicode-org/cldr-json/blob/7d2b9cb11cec08f4d333ad73209deb3df0711c3b/cldr-json/cldr-annotations-full/annotations/zh/annotations.json),
  [zh derived annotations](https://github.com/unicode-org/cldr-json/blob/7d2b9cb11cec08f4d333ad73209deb3df0711c3b/cldr-json/cldr-annotations-derived-full/annotationsDerived/zh/annotations.json),
  [en annotations](https://github.com/unicode-org/cldr-json/blob/7d2b9cb11cec08f4d333ad73209deb3df0711c3b/cldr-json/cldr-annotations-full/annotations/en/annotations.json),
  [en derived annotations](https://github.com/unicode-org/cldr-json/blob/7d2b9cb11cec08f4d333ad73209deb3df0711c3b/cldr-json/cldr-annotations-derived-full/annotationsDerived/en/annotations.json)).
  Regenerate with `python3 scripts/generate-emoji-keywords.py`; verify with `--check`.
- `crates/keytao-handwriting/src/simp.rs` embeds a Traditional-to-Simplified
  character mapping table derived from Unicode CLDR/ICU Traditional-Simplified
  transforms, restricted to pairs present in the PP-OCRv6 vocabulary.

Copyright © 2015-2024 Unicode, Inc. Licensed under the Unicode License v3
(`Unicode-3.0`). The complete upstream copyright and permission notice is in
[`LICENSE-UNICODE.txt`](crates/keytao-theme/resources/LICENSE-UNICODE.txt) and
[unicode-LICENSE.txt](flutter_app/assets/licenses/unicode-LICENSE.txt), bundled
in the App, Android assets, and iOS keyboard extension.

## Downloadable Snow Jiandao and LSSP Triple Pinyin

Snow Jiandao (`snow_jiandao`) is downloaded from
[rimeinn/rime-snow-pinyin](https://github.com/rimeinn/rime-snow-pinyin), licensed
under GPL-3.0. KeyTao extracts the upstream Rime package into its own isolated
Rime directory (`crates/keytao-app-core/src/shape_addons.rs`) and writes an
installed notice preserving source and license attribution.

LSSP Triple Pinyin (`triple_pinyin_lssp`) is downloaded from
[arsenali/rime-triple-pinyin-lssp](https://github.com/arsenali/rime-triple-pinyin-lssp),
licensed under LGPL-3.0. KeyTao installs the primary layout and namespaced Lua
modules, omitting host settings, the optional language-model patch, zianyin table
and Pinyin reverse lookup. Its fourteen dictionary tables are package-owned
copies in `lssp-dicts` from the compatible
[Wanxiang v17.0.0 release](https://github.com/amzxyz/rime-wanxiang/releases/tag/v17.0.0),
licensed under [CC BY 4.0](https://github.com/amzxyz/rime-wanxiang/blob/v17.0.0/LICENSE).
Its stroke lookup is a package-owned copy from
[rime/rime-stroke](https://github.com/rime/rime-stroke), licensed under LGPL-3.0,
renamed to `lssp_stroke`. Punctuation uses the runtime's default preset, and the
vocabulary reference uses the runtime's bundled `essay` data.

These packages are downloaded at runtime and are not bundled with KeyTao. Their
installed notices retain source and license attribution. Uninstall preserves
user customizations and learned dictionaries, including Snow's user database.

## libjd-engine

KeyTao bundles the engine library from [hronro/ime-jd](https://github.com/hronro/ime-jd),
pinned to `v0.14.0` and licensed under GPL-3.0, on macOS, Windows, Linux, and
Android, and statically links it on iOS. Each release package includes the full
license text in [libjd-engine-LICENSE.txt](flutter_app/assets/licenses/libjd-engine-LICENSE.txt) and the corresponding source location
in [libjd-engine-SOURCE.txt](flutter_app/assets/licenses/libjd-engine-SOURCE.txt).

## SenseVoice / FunASR and ggml

KeyTao's offline speech recognition engine (`crates/keytao-speech`) uses:

- SenseVoice / FunASR runtime derived from
  [QwenAudio/SenseVoice](https://github.com/QwenAudio/SenseVoice/tree/168041843dc038c1a3f6931b56b75e744cec7579/runtime/llama.cpp/funasr-sensevoice),
  licensed under [MIT](flutter_app/assets/licenses/sensevoice-LICENSE.txt).
- Minimal CPU-only ggml sources from
  [ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp/tree/8086439a4cea94c71a5dfb8fe4ad1546aebd640f/ggml),
  pinned to commit `8086439a4cea94c71a5dfb8fe4ad1546aebd640f` and licensed under
  [MIT](flutter_app/assets/licenses/ggml-LICENSE.txt), including
  `ggml-cpu/llamafile/sgemm.cpp` (Copyright 2024 Mozilla Foundation, MIT).
- Optional downloadable model: SenseVoiceSmall by FunAudioLLM / FunASR, Alibaba Group
  ([Model card](https://huggingface.co/FunAudioLLM/SenseVoiceSmall),
  [Model license](https://github.com/QwenAudio/SenseVoice/blob/main/MODEL_LICENSE.md)).
  The model notice is shipped in `flutter_app/assets/licenses/sensevoice-model-NOTICE.txt`.

## TinyASR

KeyTao bundles the TinyASR speech recognition and language identification library from
[dkaraush/tinyasr](https://github.com/dkaraush/tinyasr), pinned to commit
`8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0` and vendored unmodified in
`crates/keytao-speech/vendor/tinyasr/`, licensed under GPL-3.0-or-later
([LICENSE](crates/keytao-speech/vendor/tinyasr/LICENSE),
[tinyasr-LICENSE.txt](flutter_app/assets/licenses/tinyasr-LICENSE.txt)) with the
additional Section 7 permission for app-store distribution
([LICENSE-EXCEPTION.md](crates/keytao-speech/vendor/tinyasr/LICENSE-EXCEPTION.md),
[tinyasr-LICENSE-EXCEPTION.txt](flutter_app/assets/licenses/tinyasr-LICENSE-EXCEPTION.txt)).
Optional downloadable TinyASR language packs, `tinylid.bin`, and `silero_vad.onnx`
come from [TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)
under the same license and exception.

## PP-OCRv6 and RTen (handwriting recognition)

KeyTao's offline handwriting recognition engine (`crates/keytao-handwriting`)
uses:

- PP-OCRv6 text recognition models by PaddlePaddle / Baidu, Inc.:
  [PP-OCRv6_small_rec_onnx](https://huggingface.co/PaddlePaddle/PP-OCRv6_small_rec_onnx)
  (Android) and
  [PP-OCRv6_tiny_rec_onnx](https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_rec_onnx)
  (iOS), weight-only 8-bit quantized via
  `crates/keytao-handwriting/models/build_models.py` into `.kthw` files stored
  under `crates/keytao-handwriting/models/` and downloaded on demand from
  KeyTao's CDN, licensed under
  [Apache License 2.0](crates/keytao-handwriting/models/LICENSE-APACHE-2.0.txt).
  The upstream notice and license are shipped in
  [ppocrv6-NOTICE.txt](flutter_app/assets/licenses/ppocrv6-NOTICE.txt) and
  [ppocrv6-LICENSE.txt](flutter_app/assets/licenses/ppocrv6-LICENSE.txt).
- [RTen](https://github.com/robertknight/rten) 0.28 (`rten`, `rten-tensor`),
  Copyright © Robert Knight, dual-licensed under MIT OR Apache-2.0
  ([rten-LICENSE.txt](flutter_app/assets/licenses/rten-LICENSE.txt)).

## Test fonts

`flutter_app/test/fixtures/fonts/theme-font-*.ttf` hold ten glyphs of [LXGW WenKai](https://github.com/lxgw/LxgwWenKai) under other names and with changed line metrics (SIL Open Font License 1.1). They are used by tests only and are not part of any package.
