//! Offline SenseVoiceSmall speech recognition engine for KeyTao.
//!
//! Wraps the minimal CPU-only ggml runtime and SenseVoice SAN-M + CTC forward pass with:
//! - Strict header-only GGUF validation (`check_model`, structure id `sensevoice-small-1`)
//! - Zero-copy `mmap` / `MapViewOfFile` model loading with reusable per-run working memory
//! - Cooperative cancellation (`AtomicBool`)
//! - Streaming dictation [`Session`] producing live `Update { fixed, open, level, heard, silence_ms }`
//! - Android JNI (`ink.rea.keytao_app.speech.NativeSpeech`) and C FFI (`include/keytao_speech.h`)

pub mod audio;
pub mod c_api;
mod engine;
mod error;
mod gguf;
mod handles;
mod language;
mod session;
mod tinyasr_backend;

#[cfg(any(target_os = "android", feature = "android-jni"))]
pub mod android_jni;

pub use engine::{Recognizer, compute_fbank, recommended_threads, simd_variant};
pub use error::Error;
pub use gguf::{ModelInfo, STRUCTURE_ID, check_model};
#[cfg(feature = "test-utils")]
#[doc(hidden)]
pub use gguf::write_sparse_valid_model;
pub use session::{CancelHandle, Session, Update};
pub use tinyasr_backend::TINYASR_STRUCTURE_ID;
