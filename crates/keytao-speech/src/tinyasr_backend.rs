//! TinyASR backend for [`crate::Recognizer`].
//!
//! Reads and strictly validates `tinyasr-config-1` JSON manifests, caches at most two loaded
//! `.tzf` language packs in memory (LRU), catches any panic inside upstream `tinyasr` so it
//! becomes an [`Error`] rather than an abort, and runs per-segment recognition with beam 4.

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::Read;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use serde::Deserialize;

use crate::audio::{
    MIN_TRANSCRIBE_SAMPLES, SAMPLE_RATE, has_audible_signal, join_segments, needs_space_between,
};
use crate::engine::SegmentDecode;
use crate::error::Error;
use crate::gguf::ModelInfo;

/// Structure identifier for TinyASR config files (matches contract §2).
pub const TINYASR_STRUCTURE_ID: &str = "tinyasr-config-1";

/// Beam width used for per-segment TinyASR recognition.
const TINYASR_BEAM: usize = 4;

/// Maximum number of `.tzf` language packs kept in memory at once.
const MAX_PACKS_IN_MEMORY: usize = 2;

/// Maximum config JSON size accepted (prevents OOM on non-config files).
const MAX_CONFIG_BYTES: u64 = 256 * 1024;

/// Scratch f32 buffer soft cap kept across runs (~16 s = 1 MiB).
const PCM_F32_SHRINK_CAP: usize = SAMPLE_RATE * 16;

#[derive(Debug, Deserialize)]
struct RawTinyAsrConfig {
    format: Option<serde_json::Value>,
    languages: Option<Vec<RawLanguageEntry>>,
    lid: Option<String>,
    vad: Option<String>,
}

#[derive(Debug, Deserialize)]
struct RawLanguageEntry {
    id: String,
    code: String,
    lid: String,
    pack: String,
}

#[derive(Debug, Clone)]
pub(crate) struct TinyAsrLanguage {
    pub(crate) id: String,
    pub(crate) code: String,
    pub(crate) lid: String,
    pub(crate) pack_rel: String,
    pub(crate) pack_path: PathBuf,
}

#[derive(Debug, Clone)]
pub(crate) struct ValidatedTinyAsrConfig {
    pub(crate) tinyasr_dir: PathBuf,
    pub(crate) languages: Vec<TinyAsrLanguage>,
    pub(crate) lid_path: Option<PathBuf>,
    pub(crate) vad_rel: String,
    pub(crate) vad_path: PathBuf,
    pub(crate) file_size: u64,
}

fn panic_payload_message(payload: Box<dyn std::any::Any + Send>) -> String {
    if let Some(s) = payload.downcast_ref::<&str>() {
        (*s).to_string()
    } else if let Some(s) = payload.downcast_ref::<String>() {
        s.clone()
    } else {
        "unknown panic".to_string()
    }
}

pub(crate) fn catch_tinyasr<T>(op: &str, f: impl FnOnce() -> T) -> Result<T, Error> {
    catch_unwind(AssertUnwindSafe(f))
        .map_err(|p| Error::Engine(format!("tinyasr panicked during {op}: {}", panic_payload_message(p))))
}

/// Validates a relative path from `tinyasr.json`:
/// - Exactly 3 safe segments separated by `/`
/// - No `.`, `..`, empty segment, backslash, colon, NUL, or control chars
/// - Relative to `models_root` (= 3 levels above `tinyasr.json`)
/// - None of the 3 segments may be a symlink; intermediate segments must be directories and the
///   final segment must be a regular file.
fn resolve_safe_model_path(models_root: &Path, rel: &str, field: &str) -> Result<PathBuf, Error> {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.starts_with('\\')
        || rel.contains('\\')
        || rel.contains(':')
        || rel.bytes().any(|b| b < 0x20 || b == 0x7f)
    {
        return Err(Error::InvalidModel(format!(
            "unsafe {field} path in tinyasr config: {rel:?}"
        )));
    }
    let segments: Vec<&str> = rel.split('/').collect();
    if segments.len() != 3 {
        return Err(Error::InvalidModel(format!(
            "{field} path must have exactly 3 segments, got {}: {rel:?}",
            segments.len()
        )));
    }
    for &seg in &segments {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(Error::InvalidModel(format!(
                "unsafe segment {seg:?} in {field} path: {rel:?}"
            )));
        }
    }
    let comps: Vec<Component<'_>> = Path::new(rel).components().collect();
    if comps.len() != 3 || !comps.iter().all(|c| matches!(c, Component::Normal(_))) {
        return Err(Error::InvalidModel(format!(
            "non-normal path component in {field} path: {rel:?}"
        )));
    }

    let mut cur = models_root.to_path_buf();
    for (idx, &seg) in segments.iter().enumerate() {
        cur.push(seg);
        let meta = fs::symlink_metadata(&cur).map_err(|e| {
            Error::InvalidModel(format!(
                "{field} path segment missing ({}): {e}",
                cur.display()
            ))
        })?;
        let ft = meta.file_type();
        if ft.is_symlink() {
            return Err(Error::InvalidModel(format!(
                "symlink refused in {field} path: {}",
                cur.display()
            )));
        }
        if idx < 2 {
            if !ft.is_dir() {
                return Err(Error::InvalidModel(format!(
                    "expected directory in {field} path: {}",
                    cur.display()
                )));
            }
        } else if !ft.is_file() {
            return Err(Error::InvalidModel(format!(
                "expected regular file for {field}: {}",
                cur.display()
            )));
        }
    }
    Ok(cur)
}

fn check_magic(path: &Path, expected: &[u8], min_len: u64, label: &str) -> Result<(), Error> {
    let mut f = File::open(path)?;
    let len = f.metadata()?.len();
    if len < min_len {
        return Err(Error::InvalidModel(format!(
            "{label} file too small ({len} bytes): {}",
            path.display()
        )));
    }
    if !expected.is_empty() {
        let mut buf = vec![0u8; expected.len()];
        f.read_exact(&mut buf).map_err(|e| {
            Error::InvalidModel(format!("failed reading {label} header: {e}"))
        })?;
        if buf.as_slice() != expected {
            return Err(Error::InvalidModel(format!(
                "invalid {label} file magic: {}",
                path.display()
            )));
        }
    }
    Ok(())
}

/// Parses and validates a `tinyasr-config-1` JSON file and all referenced paths.
pub(crate) fn parse_and_validate_config(path: &Path) -> Result<ValidatedTinyAsrConfig, Error> {
    let abs_config = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()?.join(path)
    };

    let cfg_meta = fs::symlink_metadata(&abs_config)?;
    if cfg_meta.file_type().is_symlink() {
        return Err(Error::InvalidModel(
            "tinyasr config path must not be a symlink".into(),
        ));
    }
    if !cfg_meta.file_type().is_file() {
        return Err(Error::InvalidModel(
            "tinyasr config path must be a regular file".into(),
        ));
    }
    let file_size = cfg_meta.len();
    if file_size == 0 || file_size > MAX_CONFIG_BYTES {
        return Err(Error::InvalidModel(format!(
            "invalid tinyasr config size: {file_size} bytes"
        )));
    }

    let version_dir = abs_config.parent().ok_or_else(|| {
        Error::InvalidModel("tinyasr config missing version parent directory".into())
    })?;
    let tinyasr_dir = version_dir.parent().ok_or_else(|| {
        Error::InvalidModel("tinyasr config missing tinyasr parent directory".into())
    })?;
    let models_root = tinyasr_dir.parent().ok_or_else(|| {
        Error::InvalidModel("tinyasr config missing models root directory (3 levels up)".into())
    })?;

    for (label, dir) in [("version dir", version_dir), ("tinyasr dir", tinyasr_dir)] {
        let dm = fs::symlink_metadata(dir)?;
        if dm.file_type().is_symlink() || !dm.file_type().is_dir() {
            return Err(Error::InvalidModel(format!(
                "tinyasr {label} must be a real directory (not a symlink)"
            )));
        }
    }

    let raw_bytes = fs::read(&abs_config)?;
    let raw: RawTinyAsrConfig = serde_json::from_slice(&raw_bytes)
        .map_err(|e| Error::InvalidModel(format!("invalid tinyasr config JSON: {e}")))?;

    match raw.format {
        Some(serde_json::Value::String(ref fmt)) if fmt == TINYASR_STRUCTURE_ID => {}
        Some(serde_json::Value::String(fmt)) => {
            return Err(Error::UnsupportedStructure(fmt));
        }
        Some(_) => {
            return Err(Error::InvalidModel(
                "tinyasr config format must be a string".into(),
            ));
        }
        None => {
            return Err(Error::InvalidModel(
                "tinyasr config missing format field".into(),
            ));
        }
    }

    let raw_langs = raw
        .languages
        .ok_or_else(|| Error::InvalidModel("tinyasr config missing languages".into()))?;
    if raw_langs.is_empty() {
        return Err(Error::InvalidModel(
            "tinyasr config must list at least one language".into(),
        ));
    }

    let vad_rel = raw
        .vad
        .as_deref()
        .ok_or_else(|| Error::InvalidModel("tinyasr config missing vad path".into()))?;
    let vad_path = resolve_safe_model_path(models_root, vad_rel, "vad")?;

    let lid_path = match raw.lid.as_deref() {
        Some(rel) => Some(resolve_safe_model_path(models_root, rel, "lid")?),
        None if raw_langs.len() > 1 => {
            return Err(Error::InvalidModel(
                "tinyasr config with multiple languages requires lid path".into(),
            ));
        }
        None => None,
    };

    let mut seen_ids = HashSet::with_capacity(raw_langs.len());
    let mut languages = Vec::with_capacity(raw_langs.len());
    for entry in raw_langs {
        if entry.id.trim().is_empty()
            || entry.code.trim().is_empty()
            || entry.lid.trim().is_empty()
        {
            return Err(Error::InvalidModel(
                "tinyasr language entry has empty id, code, or lid".into(),
            ));
        }
        if !seen_ids.insert(entry.id.clone()) {
            return Err(Error::InvalidModel(format!(
                "duplicate language id in tinyasr config: {}",
                entry.id
            )));
        }
        let pack_path = resolve_safe_model_path(models_root, &entry.pack, "pack")?;
        languages.push(TinyAsrLanguage {
            id: entry.id,
            code: entry.code,
            lid: entry.lid,
            pack_rel: entry.pack,
            pack_path,
        });
    }

    Ok(ValidatedTinyAsrConfig {
        tinyasr_dir: tinyasr_dir.to_path_buf(),
        languages,
        lid_path,
        vad_rel: vad_rel.to_owned(),
        vad_path,
        file_size,
    })
}

/// Fast header-only validation of a `tinyasr-config-1` JSON config (called by `check_model`).
pub(crate) fn check_tinyasr_config(path: &Path) -> Result<ModelInfo, Error> {
    let cfg = parse_and_validate_config(path)?;
    check_magic(&cfg.vad_path, &[], 16, "silero_vad.onnx")?;
    if let Some(ref lid) = cfg.lid_path {
        check_magic(lid, b"TLID", 32, "tinylid.bin")?;
    }
    let mut checked_packs = HashSet::new();
    for lang in &cfg.languages {
        if checked_packs.insert(lang.pack_rel.as_str()) {
            check_magic(&lang.pack_path, b"TZF", 64, &lang.pack_rel)?;
        }
    }
    Ok(model_info_from_config(&cfg))
}

pub(crate) fn model_info_from_config(cfg: &ValidatedTinyAsrConfig) -> ModelInfo {
    ModelInfo {
        structure_id: TINYASR_STRUCTURE_ID.to_string(),
        architecture: "tinyasr".to_string(),
        input_size: 0,
        output_size: 0,
        attention_heads: 0,
        num_blocks: 0,
        tp_blocks: 0,
        kernel_size: 0,
        vocab_size: 0,
        blank_id: 0,
        tensor_count: cfg.languages.len(),
        file_size: cfg.file_size,
    }
}

/// Joins `tinyasr::Word` items into clean UTF-8 text:
/// - Never inserts spaces when `word.join` is true
/// - Never inserts spaces for unspaced scripts (Chinese, Japanese, Thai, Lao, Khmer, Burmese)
/// - Inserts spaces between words/pieces of spaced scripts (Latin, Cyrillic, Hangul, etc.)
pub(crate) fn join_tinyasr_words(words: &[tinyasr::Word]) -> String {
    let mut out = String::new();
    for w in words {
        let piece = w.text.replace('\n', " ");
        let piece = piece.trim();
        if piece.is_empty() {
            continue;
        }
        if out.is_empty() {
            out.push_str(piece);
        } else if w.join {
            out.push_str(piece);
        } else if needs_space_between(&out, piece) {
            out.push(' ');
            out.push_str(piece);
        } else {
            out.push_str(piece);
        }
    }
    out
}

/// TinyASR backend holding validated config, at most 2 loaded `.tzf` packs (LRU),
/// and an optional `tinylid` + standalone Silero VAD (only when >1 language is enabled).
pub(crate) struct TinyAsrBackend {
    config: ValidatedTinyAsrConfig,
    threads: usize,
    active_lang_idx: usize,
    last_sure_lang_id: Option<String>,
    /// LRU cache of loaded packs (`pack_rel`, boxed `tinyasr::Models`), `len() <= 2`.
    /// The back element is the most recently used pack.
    packs: Vec<(String, Box<tinyasr::Models>)>,
    lid_model: Option<Box<tinyasr::lid::Model>>,
    lid_vad: Option<Box<tinyasr::Vad>>,
    pcm_f32: Vec<f32>,
}

impl TinyAsrBackend {
    pub(crate) fn open(path: &Path, threads: usize) -> Result<(Self, ModelInfo), Error> {
        let cfg = parse_and_validate_config(path)?;
        let info = model_info_from_config(&cfg);
        let threads = threads.max(1);

        let remembered = read_last_language(&cfg.tinyasr_dir);
        let initial_idx = remembered
            .as_deref()
            .and_then(|id| cfg.languages.iter().position(|l| l.id == id))
            .unwrap_or(0);

        let (lid_model, lid_vad) = if cfg.languages.len() > 1 {
            let lid_path = cfg.lid_path.as_ref().ok_or_else(|| {
                Error::InvalidModel("missing lid path for multi-language tinyasr config".into())
            })?;
            let vad_bytes = fs::read(&cfg.vad_path)?;
            let mut lid = catch_tinyasr("lid::Model::from_file", || {
                tinyasr::lid::Model::from_file(lid_path)
            })?
            .map_err(|e| Error::InvalidModel(format!("failed to load tinylid: {e}")))?;
            catch_tinyasr("lid::Model::set_vad", || lid.set_vad(&vad_bytes))?
                .map_err(|e| Error::InvalidModel(format!("failed to load VAD for tinylid: {e}")))?;
            lid.set_threads(threads.min(2));

            let vad = catch_tinyasr("Vad::from_onnx", || tinyasr::Vad::from_onnx(&vad_bytes))?
                .map_err(|e| Error::InvalidModel(format!("failed to load silero_vad.onnx: {e}")))?;
            (Some(Box::new(lid)), Some(Box::new(vad)))
        } else {
            (None, None)
        };

        let mut backend = Self {
            config: cfg,
            threads,
            active_lang_idx: initial_idx,
            last_sure_lang_id: remembered,
            packs: Vec::with_capacity(MAX_PACKS_IN_MEMORY),
            lid_model,
            lid_vad,
            pcm_f32: Vec::new(),
        };

        // Load initial pack (if remembered language's pack fails and differs from index 0,
        // fall back to index 0; if index 0 fails, return the error).
        if let Err(err) = backend.ensure_pack_loaded(initial_idx) {
            if initial_idx != 0 {
                eprintln!(
                    "keytao-speech: failed to load remembered pack for {}: {err}; falling back to {}",
                    backend.config.languages[initial_idx].id,
                    backend.config.languages[0].id
                );
                backend.active_lang_idx = 0;
                backend.ensure_pack_loaded(0)?;
            } else {
                return Err(err);
            }
        }

        Ok((backend, info))
    }

    pub(crate) fn languages(&self) -> &[TinyAsrLanguage] {
        &self.config.languages
    }

    pub(crate) fn active_lang_idx(&self) -> usize {
        self.active_lang_idx
    }

    pub(crate) fn active_language_id(&self) -> &str {
        &self.config.languages[self.active_lang_idx].id
    }

    pub(crate) fn has_multi_language(&self) -> bool {
        self.config.languages.len() > 1 && self.lid_model.is_some() && self.lid_vad.is_some()
    }

    pub(crate) fn lid_model(&self) -> Option<&tinyasr::lid::Model> {
        self.lid_model.as_deref()
    }

    pub(crate) fn lid_vad(&self) -> Option<&tinyasr::Vad> {
        self.lid_vad.as_deref()
    }

    pub(crate) fn loaded_pack_count(&self) -> usize {
        self.packs.len()
    }

    /// Resets the active language at the start of a new dictation to `last-language` (if still
    /// enabled), else the first language in the config.
    pub(crate) fn reset_for_new_dictation(&mut self) {
        if self.config.languages.len() <= 1 {
            self.active_lang_idx = 0;
            return;
        }
        let target = self
            .last_sure_lang_id
            .as_deref()
            .and_then(|id| self.config.languages.iter().position(|l| l.id == id))
            .or_else(|| {
                let on_disk = read_last_language(&self.config.tinyasr_dir);
                let idx = on_disk
                    .as_deref()
                    .and_then(|id| self.config.languages.iter().position(|l| l.id == id));
                if idx.is_some() {
                    self.last_sure_lang_id = on_disk;
                }
                idx
            })
            .unwrap_or(0);

        if target != self.active_lang_idx {
            if let Err(err) = self.switch_language(target) {
                eprintln!(
                    "keytao-speech: failed to load initial pack for {}: {err}",
                    self.config.languages[target].id
                );
            }
        }
    }

    /// Best-effort persistence of the last sure language id into `tinyasr/last-language`.
    pub(crate) fn remember_sure_language(&mut self, lang_idx: usize) {
        let id = self.config.languages[lang_idx].id.clone();
        self.last_sure_lang_id = Some(id.clone());
        write_last_language_best_effort(&self.config.tinyasr_dir, &id);
    }

    /// Switches to `lang_idx`, loading its pack into the 2-pack LRU cache if needed.
    /// Keeps the current active pack alive if loading the new pack fails.
    pub(crate) fn switch_language(&mut self, lang_idx: usize) -> Result<(), Error> {
        if lang_idx >= self.config.languages.len() {
            return Err(Error::Engine(format!(
                "invalid tinyasr language index {lang_idx}"
            )));
        }
        self.ensure_pack_loaded(lang_idx)?;
        self.active_lang_idx = lang_idx;
        Ok(())
    }

    fn ensure_pack_loaded(&mut self, lang_idx: usize) -> Result<(), Error> {
        let lang = &self.config.languages[lang_idx];
        let pack_rel = lang.pack_rel.clone();
        let lang_code = lang.code.clone();

        if let Some(pos) = self.packs.iter().position(|(k, _)| k == &pack_rel) {
            let entry = self.packs.remove(pos);
            self.packs.push(entry);
            return Ok(());
        }

        // A recognizer stays open for a long time: check the whole paths again before loading.
        let models_root = self.config.tinyasr_dir.parent().ok_or_else(|| {
            Error::InvalidModel("tinyasr config missing models root directory".into())
        })?;
        let pack_path = resolve_safe_model_path(models_root, &pack_rel, "pack")?;
        let vad_path = resolve_safe_model_path(models_root, &self.config.vad_rel, "vad")?;

        // Keep the current active pack as MRU (back of vec) and evict only the LRU non-current
        // pack BEFORE loading so at most 2 packs exist in memory even during a load.
        let active_rel = self.config.languages[self.active_lang_idx].pack_rel.clone();
        if let Some(pos) = self.packs.iter().position(|(k, _)| k == &active_rel) {
            let entry = self.packs.remove(pos);
            self.packs.push(entry);
        }
        while self.packs.len() >= MAX_PACKS_IN_MEMORY {
            self.packs.remove(0);
        }

        let threads = self.threads;
        let mut models = catch_tinyasr("Models::load_file", || {
            tinyasr::Models::load_file(&pack_path, &vad_path)
        })?
        .map_err(|e| Error::InvalidModel(format!("failed to load pack {pack_rel}: {e}")))?;

        // Verify the loaded pack actually supports the configured language code.
        catch_tinyasr("Transcription::new(validate)", || {
            tinyasr::Transcription::new(&models, &lang_code, TINYASR_BEAM)
        })?
        .map_err(|e| {
            Error::InvalidModel(format!(
                "pack {pack_rel} does not support language {lang_code}: {e}"
            ))
        })?;

        models.set_threads(threads);
        self.packs.push((pack_rel, Box::new(models)));
        Ok(())
    }

    pub(crate) fn transcribe_segment(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<SegmentDecode, Error> {
        if cancel.load(Ordering::Relaxed) {
            return Err(Error::Cancelled);
        }
        if samples.len() < MIN_TRANSCRIBE_SAMPLES || !has_audible_signal(samples) {
            return Ok(SegmentDecode::default());
        }

        self.ensure_pack_loaded(self.active_lang_idx)?;
        let lang_code = self.config.languages[self.active_lang_idx].code.clone();

        self.pcm_f32.clear();
        self.pcm_f32.reserve(samples.len());
        for &s in samples {
            self.pcm_f32.push(f32::from(s) / 32768.0);
        }

        let models = self
            .packs
            .last()
            .map(|(_, m)| m.as_ref())
            .ok_or_else(|| Error::Engine("active tinyasr pack not loaded".into()))?;
        let pcm = &self.pcm_f32;

        let decode_res = catch_tinyasr("Transcription", || -> Result<String, Error> {
            let mut tr = tinyasr::Transcription::new(models, &lang_code, TINYASR_BEAM)
                .map_err(|e| Error::Engine(format!("tinyasr Transcription::new failed: {e}")))?;
            tr.push(pcm);
            tr.finish();
            let mut combined = String::new();
            while let Some(piece) = tr.next() {
                if cancel.load(Ordering::Relaxed) {
                    return Err(Error::Cancelled);
                }
                let piece_text = join_tinyasr_words(&piece);
                if !piece_text.is_empty() {
                    combined = join_segments(&combined, &piece_text);
                }
            }
            if cancel.load(Ordering::Relaxed) {
                return Err(Error::Cancelled);
            }
            Ok(combined)
        })?;

        if self.pcm_f32.capacity() > PCM_F32_SHRINK_CAP {
            self.pcm_f32.clear();
            self.pcm_f32.shrink_to(PCM_F32_SHRINK_CAP);
        }

        let text = decode_res?;
        Ok(SegmentDecode {
            text,
            sparse_single_word: None,
        })
    }

    /// Single-shot transcription: when multiple languages are enabled, runs LID once on the
    /// complete audio (contract §4 end-of-dictation rule) before transcribing.
    pub(crate) fn transcribe(
        &mut self,
        samples: &[i16],
        cancel: &AtomicBool,
    ) -> Result<String, Error> {
        if cancel.load(Ordering::Relaxed) {
            return Err(Error::Cancelled);
        }
        if samples.len() < MIN_TRANSCRIBE_SAMPLES || !has_audible_signal(samples) {
            return Ok(String::new());
        }
        if self.has_multi_language() {
            self.reset_for_new_dictation();
            crate::language::detect_for_single_shot(self, samples, cancel)?;
        }
        Ok(self.transcribe_segment(samples, cancel)?.text)
    }
}

/// The file with the last sure language, or `None` when it or its folder is a link.
fn last_language_file(tinyasr_dir: &Path) -> Option<PathBuf> {
    let path = tinyasr_dir.join("last-language");
    let linked = |p: &Path| fs::symlink_metadata(p).is_ok_and(|meta| meta.file_type().is_symlink());
    (!linked(tinyasr_dir) && !linked(&path)).then_some(path)
}

fn read_last_language(tinyasr_dir: &Path) -> Option<String> {
    let path = last_language_file(tinyasr_dir)?;
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.file_type().is_file() || meta.len() > 64 {
        return None;
    }
    let text = fs::read_to_string(&path).ok()?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn write_last_language_best_effort(tinyasr_dir: &Path, lang_id: &str) {
    let Some(path) = last_language_file(tinyasr_dir) else {
        return;
    };
    let tmp = tinyasr_dir.join(format!(
        ".last-language.tmp.{}",
        std::process::id()
    ));
    if fs::write(&tmp, lang_id.as_bytes()).is_ok() {
        if fs::rename(&tmp, &path).is_err() {
            let _ = fs::remove_file(&tmp);
            let _ = fs::write(&path, lang_id.as_bytes());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::audio::join_segments;
    use tempfile::TempDir;

    #[cfg(unix)]
    #[test]
    fn last_language_is_not_read_or_written_through_a_link() {
        let dir = TempDir::new().unwrap();
        let (real, linked) = (dir.path().join("real"), dir.path().join("linked"));
        fs::create_dir(&real).unwrap();
        std::os::unix::fs::symlink(&real, &linked).unwrap();
        write_last_language_best_effort(&real, "ja");
        assert_eq!(read_last_language(&real).as_deref(), Some("ja"));
        assert_eq!(read_last_language(&linked), None);
        write_last_language_best_effort(&linked, "en");
        assert_eq!(read_last_language(&real).as_deref(), Some("ja"));
    }

    fn make_dummy_layout() -> (TempDir, PathBuf) {
        let dir = TempDir::new().unwrap();
        let root = dir.path().join("models");
        fs::create_dir_all(root.join("tinyasr/v1")).unwrap();
        fs::create_dir_all(root.join("tinyasr-zh/v1")).unwrap();
        fs::create_dir_all(root.join("tinyasr-lid/v1")).unwrap();
        fs::create_dir_all(root.join("tinyasr-vad/v1")).unwrap();
        fs::create_dir_all(dir.path().join("escape")).unwrap();
        let mut tzf = b"TZF6".to_vec();
        tzf.resize(128, 0);
        fs::write(root.join("tinyasr-zh/v1/zh.tzf"), &tzf).unwrap();
        fs::write(dir.path().join("escape/evil.tzf"), &tzf).unwrap();
        let mut lid = b"TLID".to_vec();
        lid.resize(64, 0);
        fs::write(root.join("tinyasr-lid/v1/tinylid.bin"), &lid).unwrap();
        fs::write(root.join("tinyasr-vad/v1/silero_vad.onnx"), [0u8; 64]).unwrap();
        let cfg_path = root.join("tinyasr/v1/tinyasr.json");
        let cfg = r#"{"format":"tinyasr-config-1","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-zh/v1/zh.tzf"}],"lid":"tinyasr-lid/v1/tinylid.bin","vad":"tinyasr-vad/v1/silero_vad.onnx"}"#;
        fs::write(&cfg_path, cfg).unwrap();
        (dir, cfg_path)
    }

    #[test]
    fn config_path_validation_refuses_traversal_absolute_symlink_and_unknown_format() {
        let (dir, cfg_path) = make_dummy_layout();
        let root = dir.path().join("models");

        // Valid baseline passes check_tinyasr_config
        let info = check_tinyasr_config(&cfg_path).expect("valid config passes");
        assert_eq!(info.structure_id, TINYASR_STRUCTURE_ID);

        // Unknown format refused with UnsupportedStructure
        let bad_fmt = root.join("tinyasr/v1/bad_fmt.json");
        fs::write(
            &bad_fmt,
            r#"{"format":"tinyasr-config-99","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-zh/v1/zh.tzf"}],"vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();
        assert!(matches!(
            check_tinyasr_config(&bad_fmt),
            Err(Error::UnsupportedStructure(ref s)) if s == "tinyasr-config-99"
        ));

        // Empty languages refused
        let empty_langs = root.join("tinyasr/v1/empty_langs.json");
        fs::write(
            &empty_langs,
            r#"{"format":"tinyasr-config-1","languages":[],"vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();
        assert!(matches!(
            check_tinyasr_config(&empty_langs),
            Err(Error::InvalidModel(_))
        ));

        // Path traversal (.. including a real 3-segment target outside models_root), absolute path,
        // wrong segment count, backslash, colon -> all refused
        for bad_pack in [
            "../escape/evil.tzf",
            "../tinyasr-zh/zh.tzf",
            "tinyasr-zh/../zh.tzf",
            "tinyasr-zh/v1/..",
            "./tinyasr-zh/zh.tzf",
            "/etc/passwd",
            "/tmp/a/b.tzf",
            "C:/tinyasr-zh/zh.tzf",
            "tinyasr-zh\\v1\\zh.tzf",
            "tinyasr-zh/zh.tzf",
            "a/b/c/d.tzf",
            "tinyasr-zh//zh.tzf",
            "tinyasr-missing/v1/zh.tzf",
        ] {
            let p = root.join("tinyasr/v1/bad_pack.json");
            let json = serde_json::json!({
                "format": "tinyasr-config-1",
                "languages": [{"id":"zh","code":"zh-Hans","lid":"zh","pack": bad_pack}],
                "lid": "tinyasr-lid/v1/tinylid.bin",
                "vad": "tinyasr-vad/v1/silero_vad.onnx"
            });
            fs::write(&p, serde_json::to_vec(&json).unwrap()).unwrap();
            assert!(
                check_tinyasr_config(&p).is_err(),
                "must refuse unsafe/missing pack path: {bad_pack:?}"
            );
        }

        // Symlink file, symlink directory, and symlink config -> all refused on Unix
        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;

            // 1. Pack file is a symlink
            fs::create_dir_all(root.join("tinyasr-sym/v1")).unwrap();
            symlink(
                root.join("tinyasr-zh/v1/zh.tzf"),
                root.join("tinyasr-sym/v1/zh.tzf"),
            )
            .unwrap();
            let p_sym = root.join("tinyasr/v1/sym_file.json");
            fs::write(
                &p_sym,
                r#"{"format":"tinyasr-config-1","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-sym/v1/zh.tzf"}],"vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
            )
            .unwrap();
            assert!(
                check_tinyasr_config(&p_sym).is_err(),
                "file symlink must be refused"
            );

            // 2. Pack parent dir is a symlink
            symlink(root.join("tinyasr-zh"), root.join("tinyasr-dirlink")).unwrap();
            let p_dir = root.join("tinyasr/v1/sym_dir.json");
            fs::write(
                &p_dir,
                r#"{"format":"tinyasr-config-1","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-dirlink/v1/zh.tzf"}],"vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
            )
            .unwrap();
            assert!(
                check_tinyasr_config(&p_dir).is_err(),
                "directory symlink must be refused"
            );

            // 3. Config file itself is a symlink
            let cfg_link = root.join("tinyasr/v1/link_cfg.json");
            symlink(&cfg_path, &cfg_link).unwrap();
            assert!(
                check_tinyasr_config(&cfg_link).is_err(),
                "config symlink must be refused"
            );
        }

        // Damaged pack (wrong magic / truncated) refused by check_tinyasr_config
        fs::create_dir_all(root.join("tinyasr-bad/v1")).unwrap();
        fs::write(root.join("tinyasr-bad/v1/bad.tzf"), b"NOT_A_TZF_FILE_AT_ALL_000000000000000000000000000000000000000000000000").unwrap();
        let p_bad = root.join("tinyasr/v1/bad_magic.json");
        fs::write(
            &p_bad,
            r#"{"format":"tinyasr-config-1","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-bad/v1/bad.tzf"}],"vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();
        assert!(
            check_tinyasr_config(&p_bad).is_err(),
            "damaged pack magic must be refused"
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_linked_config_is_refused_before_it_is_opened() {
        // The file itself, its version folder and the `tinyasr` folder.
        for level in 0..3 {
            let (dir, cfg_path) = make_dummy_layout();
            // What the link leads to would be opened as a model of the other engine.
            fs::write(&cfg_path, b"GGUF").unwrap();
            let linked = cfg_path.ancestors().nth(level).unwrap();
            let outside = dir.path().join("escape/moved");
            fs::rename(linked, &outside).unwrap();
            std::os::unix::fs::symlink(&outside, linked).unwrap();
            for result in [
                crate::check_model(&cfg_path).map(|_| ()),
                crate::Recognizer::open(&cfg_path).map(|_| ()),
            ] {
                let message = result.unwrap_err().to_string();
                assert!(message.contains("symlink"), "level {level}: {message}");
            }
        }
    }

    #[test]
    fn catch_tinyasr_turns_panic_into_error_without_abort() {
        let res: Result<(), Error> = catch_tinyasr("test_op", || {
            panic!("simulated tinyasr panic");
        });
        match res {
            Err(Error::Engine(msg)) => {
                assert!(msg.contains("tinyasr panicked"), "unexpected msg: {msg}");
                assert!(msg.contains("simulated tinyasr panic"), "unexpected msg: {msg}");
            }
            other => panic!("expected Error::Engine, got {other:?}"),
        }
    }

    #[test]
    fn join_segments_and_words_respect_unspaced_and_spaced_scripts() {
        // Unspaced: Chinese, Cantonese, Japanese, Thai, Lao, Khmer, Burmese
        assert_eq!(join_segments("你好。", "世界。"), "你好。世界。");
        assert_eq!(join_segments("呢幾個字", "都表達唔到"), "呢幾個字都表達唔到");
        assert_eq!(join_segments("こんにちは。", "世界。"), "こんにちは。世界。");
        assert_eq!(join_segments("สวัสดี", "ครับ"), "สวัสดีครับ");
        assert_eq!(join_segments("ສະບາຍດີ", "ບໍ່"), "ສະບາຍດີບໍ່");
        assert_eq!(join_segments("សួស្តី។", "កម្ពុជា"), "សួស្តី។កម្ពុជា");
        assert_eq!(join_segments("မင်္ဂလာပါ။", "ခင်ဗျာ"), "မင်္ဂလာပါ။ခင်ဗျာ");

        // Spaced: English, Korean, Russian, French, Arabic
        assert_eq!(join_segments("Hello.", "World."), "Hello. World.");
        assert_eq!(join_segments("조금만", "생각을"), "조금만 생각을");
        assert_eq!(join_segments("안녕하세요.", "반갑습니다."), "안녕하세요. 반갑습니다.");
        assert_eq!(join_segments("Привет.", "Мир!"), "Привет. Мир!");
        assert_eq!(join_segments("Café", "crème"), "Café crème");
        assert_eq!(join_segments("مرحبا.", "كيف"), "مرحبا. كيف");

        // join_tinyasr_words across unspaced vs spaced words even when join=false
        let zh_words = vec![
            tinyasr::Word { text: "游猎活动。".into(), start: 0.0, end: 1.0, join: false },
            tinyasr::Word { text: "也是亮点。".into(), start: 1.0, end: 2.0, join: false },
        ];
        assert_eq!(join_tinyasr_words(&zh_words), "游猎活动。也是亮点。");

        let ko_words = vec![
            tinyasr::Word { text: "조금만".into(), start: 0.0, end: 0.5, join: false },
            tinyasr::Word { text: "생각을".into(), start: 0.5, end: 1.0, join: false },
        ];
        assert_eq!(join_tinyasr_words(&ko_words), "조금만 생각을");

        let en_words = vec![
            tinyasr::Word { text: "Hello".into(), start: 0.0, end: 0.5, join: false },
            tinyasr::Word { text: "world.".into(), start: 0.5, end: 1.0, join: false },
        ];
        assert_eq!(join_tinyasr_words(&en_words), "Hello world.");
    }
}
