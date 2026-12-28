# `keytao-speech`

Offline SenseVoiceSmall speech recognition engine for KeyTao on CPU-only `ggml`.

## Design

- **Vendored sources (`vendor/`)**:
  - `vendor/ggml/`: unchanged minimal CPU-only ggml files from `ggml-org/llama.cpp` commit `8086439a4cea94c71a5dfb8fe4ad1546aebd640f` (MIT).
  - `vendor/sensevoice/`: our C++ library wrapper derived from `QwenAudio/SenseVoice` `funasr-sensevoice/funasr-sensevoice.cpp` (MIT) plus runtime SIMD dispatch wrappers for `llamafile_sgemm`.
  - Verify upstream parity with: `python3 crates/keytao-speech/vendor/sync-vendor.py --check`.
  - Built entirely offline via `build.rs` and `cc` (no CMake, no network download during build).
- **Header validation (`check_model`)**:
  - Reads only the GGUF header (~422 KB) in safe Rust, validates structure id `sensevoice-small-1` (`general.architecture == "sensevoice-small"`), metadata types, duplicate keys, alignment power-of-two, tensor shapes/types, and tensor bounds against file length.
  - Rejects empty, truncated, damaged, or foreign files with a typed `Error` without ever calling `abort` or `GGML_ASSERT`.
- **Zero-copy memory mapping**:
  - Maps the model file (`mmap` on Unix, `MapViewOfFile` with `FILE_SHARE_READ` on Windows) and binds ggml tensors directly into the mapping without copying the 254 MB weights.
  - Keeps backend, graph allocator, and 16 MB graph metadata buffer reusable across runs, freeing all memory on `Drop`.
  - **Behavior if the model file changes or is deleted while open**:
    - **Unix (macOS, iOS, Linux, Android)**:
      - Unlinking / atomic rename of the path leaves the mapped inode intact; subsequent runs continue cleanly without crashing.
      - In-place truncation or modification of the mapped inode is detected by `fstat` (`len` / `mtime`) before touching mapped pages, returning `Err(Error::ModelFileChanged)` instead of taking `SIGBUS`.
    - **Windows**:
      - Opened with `FILE_SHARE_READ` only (no write/delete sharing) and backed by `CreateFileMappingW` / `MapViewOfFile`, so the OS blocks concurrent writes, truncation, and deletion while open.
- **Runtime SIMD dispatch**:
  - macOS arm64: static `armv8.2-a+dotprod`.
  - Android / Linux / iOS / Windows arm64: compiled twice (`armv8-a` base + `armv8.2-a+dotprod`) and selected at runtime via `getauxval(AT_HWCAP)` / `sysctlbyname("hw.optional.arm.FEAT_DotProd")` / `IsProcessorFeaturePresent`.
  - x86_64 (all OSes): compiled twice (baseline x86-64 + `AVX2/FMA/F16C`) and selected at runtime via CPUID + XGETBV.
  - Android armv7 (`armeabi-v7a`): NEON (`-mfpu=neon`).
  - No unguarded ISA instructions execute on older CPUs.
- **Streaming `Session`**:
  - Runs on one worker thread on top of `Recognizer::transcribe`, never blocking `push(&[i16])`.
  - Starts a live pass when >= 300 ms of new speech audio has accumulated and the previous pass has ended (never queues).
  - Cuts permanently into `fixed` after ~600 ms of post-speech pause or at the quietest window in `[10 s, 15 s]` when `open` exceeds 15 s.
  - Discards leading and long silence while retaining 200 ms pre-roll before speech; suppresses trailing `。，？！` in `open` and never replaces non-empty `open` with empty.
  - Tracks `Update { fixed, open, level, heard, silence_ms }` counted strictly in pushed samples, emitting updates at least every 200 ms of pushed sound even when text is unchanged.

## Android JNI (`ink.rea.keytao_app.speech.NativeSpeech`)

Build stripped, 16 KB page-aligned `libkeytao_speech.so` for `arm64-v8a`, `armeabi-v7a`, and `x86_64`:

```bash
scripts/build-android-speech.sh
```

Kotlin interface:

```kotlin
package ink.rea.keytao_app.speech

fun interface SpeechUpdateListener {
    fun onUpdate(fixed: String, open: String, level: Float, heard: Boolean, silenceMs: Int)
}

object NativeSpeech {
    init { System.loadLibrary("keytao_speech") }
    external fun checkModel(path: String): String
    external fun open(path: String): Long
    external fun transcribe(handle: Long, samples: ShortArray): String
    external fun start(handle: Long, listener: SpeechUpdateListener?)
    external fun push(handle: Long, samples: ShortArray, length: Int)
    external fun finish(handle: Long): String
    external fun cancel(handle: Long)
    external fun close(handle: Long)
}
```

## iOS Static Library

Build `libkeytao_speech.a` and stage `include/keytao_speech.h` for device (`aarch64-apple-ios`) and simulator (`aarch64-apple-ios-sim`):

```bash
scripts/build-ios-speech.sh --target aarch64-apple-ios
scripts/build-ios-speech.sh --target aarch64-apple-ios-sim
```

## Tests

```bash
# Offline unit tests (no model required)
cargo test -p keytao-speech

# Full model-backed integration suite
KEYTAO_SPEECH_MODEL=/path/to/sensevoice-small-q8.gguf \
  cargo test -p keytao-speech -- --ignored --test-threads=1
```
