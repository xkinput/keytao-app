//! Single source of truth for downloadable PP-OCRv6 handwriting models.
//!
//! Model binaries live in `crates/keytao-handwriting/models/` in the repository
//! (the source for CDN upload and local tests) and are downloaded on first use
//! on phones rather than bundled inside the APK/IPA.

use std::fs::File;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use serde::Serialize;
use sha2::{Digest, Sha256};

pub const CDN_BASE_URL: &str = "https://dl.keytao.rea.ink";
pub const MODELS_DIR_NAME: &str = "handwriting-models";
pub const HANDWRITING_LICENSE_FILE: &str = "LICENSE-APACHE-2.0.txt";

/// Immutable specification of one downloadable handwriting recognition model.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ModelSpec {
    pub id: &'static str,
    pub file_name: &'static str,
    pub size: u64,
    pub sha256: &'static str,
}

/// Serializable descriptor returned to native iOS/Android callers.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelDescriptor {
    pub id: String,
    pub file_name: String,
    pub size: u64,
    pub sha256: String,
    pub url: String,
}

/// Android model: PP-OCRv6_small_rec (weight-only int8 ONNX, 18,708 chars).
pub const SMALL_MODEL: ModelSpec = ModelSpec {
    id: "handwriting-small",
    file_name: "ppocrv6-small.onnx",
    size: 5_633_895,
    sha256: "e549d5e831f56eaf01e702c5182b21a359c2ba43a9c1c80e4612eed7e5f6cac8",
};

/// iPhone model: PP-OCRv6_tiny_rec (weight-only int8 ONNX, 6,904 chars).
pub const TINY_MODEL: ModelSpec = ModelSpec {
    id: "handwriting-tiny",
    file_name: "ppocrv6-tiny.onnx",
    size: 1_244_425,
    sha256: "d3d539102a39fd4628b76be07b52a8b8f5ff9e40b7ee1d1be92ac7aca017d448",
};

impl ModelSpec {
    /// First 12 lowercase hex characters of `sha256`, used as the CDN version segment.
    pub fn hash_prefix(&self) -> &'static str {
        &self.sha256[..12]
    }

    /// Relative object key on R2 / CDN.
    pub fn cdn_key(&self) -> String {
        format!(
            "schemes/packages/models/{}/{}/{}",
            self.id,
            self.hash_prefix(),
            self.file_name
        )
    }

    /// Public HTTPS download URL on the KeyTao CDN.
    pub fn url(&self) -> String {
        format!("{CDN_BASE_URL}/{}", self.cdn_key())
    }

    /// Convert to a JSON-serializable descriptor for FFI/JNI callers.
    pub fn descriptor(&self) -> ModelDescriptor {
        ModelDescriptor {
            id: self.id.to_string(),
            file_name: self.file_name.to_string(),
            size: self.size,
            sha256: self.sha256.to_string(),
            url: self.url(),
        }
    }

    /// Final installed file path inside `models_dir`.
    pub fn file_path(&self, models_dir: &Path) -> PathBuf {
        models_dir.join(self.file_name)
    }
}

/// Returns the handwriting model for the current mobile target, or `None` on desktop.
pub fn current_platform_model() -> Option<&'static ModelSpec> {
    #[cfg(target_os = "android")]
    {
        Some(&SMALL_MODEL)
    }
    #[cfg(target_os = "ios")]
    {
        Some(&TINY_MODEL)
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        None
    }
}

/// Android handwriting-models root inside `context.dataDir` (`no_backup/handwriting-models`).
pub fn android_models_dir(app_data_dir: &Path) -> PathBuf {
    app_data_dir.join("no_backup").join(MODELS_DIR_NAME)
}

/// iOS handwriting-models root beside `speech-models` inside the App Group container.
pub fn ios_models_dir(user_root: &Path) -> PathBuf {
    user_root
        .parent()
        .unwrap_or(user_root)
        .join(MODELS_DIR_NAME)
}

/// Streaming SHA-256 hex digest of a file without loading the whole file into RAM.
pub fn sha256_file_hex(path: &Path) -> io::Result<(u64, String)> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok((total, hex))
}

/// Verify that `path` is a regular file matching `spec.size` and `spec.sha256`.
///
/// If `path` is a directory, checks `path.join(spec.file_name)`.
pub fn verify_installed_file(path: &Path, spec: &ModelSpec) -> bool {
    let candidate = if path.is_dir() {
        spec.file_path(path)
    } else {
        path.to_path_buf()
    };
    let Ok(meta) = std::fs::symlink_metadata(&candidate) else {
        return false;
    };
    if !meta.is_file() || meta.len() != spec.size {
        return false;
    }
    matches!(
        sha256_file_hex(&candidate),
        Ok((size, hex)) if size == spec.size && hex.eq_ignore_ascii_case(spec.sha256)
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_constants_match_committed_files() {
        let models_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("models");
        for spec in [SMALL_MODEL, TINY_MODEL] {
            let path = models_dir.join(spec.file_name);
            let (size, sha) = sha256_file_hex(&path)
                .unwrap_or_else(|e| panic!("missing committed model {}: {e}", path.display()));
            assert_eq!(size, spec.size, "size mismatch for {}", spec.id);
            assert_eq!(sha, spec.sha256, "sha256 mismatch for {}", spec.id);
            assert!(verify_installed_file(&path, &spec));
            assert!(verify_installed_file(&models_dir, &spec));
            assert_eq!(
                spec.url(),
                format!(
                    "https://dl.keytao.rea.ink/schemes/packages/models/{}/{}/{}",
                    spec.id,
                    &spec.sha256[..12],
                    spec.file_name
                )
            );
        }
    }
}
