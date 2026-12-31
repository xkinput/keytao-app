//! Offline Chinese/multilingual handwriting recognition on PP-OCRv6 + rten.
//!
//! Zero dependency on librime. Designed for lazy loading on the first stroke
//! and full memory reclamation via [`Recognizer::unload`].

#[cfg(feature = "inference")]
pub mod ctc;
#[cfg(feature = "inference")]
pub mod filter;
pub mod model_spec;
#[cfg(feature = "inference")]
pub mod raster;
pub mod session;
#[cfg(feature = "inference")]
pub mod simp;

#[cfg(feature = "inference")]
use std::collections::HashSet;
#[cfg(feature = "inference")]
use std::fmt;
#[cfg(feature = "inference")]
use std::path::Path;
#[cfg(feature = "inference")]
use std::sync::atomic::{AtomicU64, Ordering};
#[cfg(feature = "inference")]
use std::sync::{Arc, Mutex};

#[cfg(feature = "inference")]
use rten::{Model, ModelOptions, RunOptions, ThreadPool};
#[cfg(feature = "inference")]
use rten_tensor::prelude::*;
#[cfg(feature = "inference")]
use rten_tensor::NdTensor;
use serde::{Deserialize, Serialize};

pub use model_spec::{
    android_models_dir, current_platform_model, ios_models_dir, sha256_file_hex,
    verify_installed_file, ModelDescriptor, ModelSpec, CDN_BASE_URL, HANDWRITING_LICENSE_FILE,
    MODELS_DIR_NAME, SMALL_MODEL, TINY_MODEL,
};
pub use session::{
    auto_commit_pause_ms, is_certain_result, parse_candidates_json, Session, SessionEffect,
    SessionPhase, SessionResponse, SessionState, CERTAIN_PAUSE_MS, UNCERTAIN_PAUSE_MS,
};

pub const DEFAULT_MAX_CANDIDATES: usize = 10;
pub const MAX_CANDIDATES_LIMIT: usize = 10;

/// One recognized candidate string with its confidence score in `[0.0, 1.0]`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Candidate {
    pub text: String,
    pub score: f32,
}

/// Options controlling one recognition call.
#[derive(Clone, Debug)]
pub struct RecognizeOptions {
    /// Writing area width in the same coordinate units as stroke points.
    pub area_width: f32,
    /// Writing area height in the same coordinate units as stroke points.
    pub area_height: f32,
    /// Maximum number of returned candidates (clamped to `1..=10`).
    pub max_candidates: usize,
    /// When both simplified and traditional forms are plausible within a small
    /// score margin, place the simplified form first and keep the traditional form.
    pub prefer_simplified: bool,
    /// Optional generation token; if `Some(g)` and `cancel()` has advanced the
    /// recognizer's latest generation past `g`, the run bails out early.
    pub generation: Option<u64>,
}

impl Default for RecognizeOptions {
    fn default() -> Self {
        Self {
            area_width: 1.0,
            area_height: 1.0,
            max_candidates: DEFAULT_MAX_CANDIDATES,
            prefer_simplified: true,
            generation: None,
        }
    }
}

/// Outcome of a recognition call.
#[cfg(feature = "inference")]
#[derive(Clone, Debug)]
pub enum RecognizeOutcome {
    Candidates(Vec<Candidate>),
    Cancelled,
}

#[cfg(feature = "inference")]
#[derive(Debug)]
pub enum Error {
    NotLoaded,
    Load(String),
    MissingDictionary,
    InvalidModel(String),
    Run(String),
}

#[cfg(feature = "inference")]
impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::NotLoaded => write!(f, "handwriting model is not loaded"),
            Error::Load(msg) => write!(f, "failed to load handwriting model: {msg}"),
            Error::MissingDictionary => write!(f, "model is missing keytao_dict metadata"),
            Error::InvalidModel(msg) => write!(f, "invalid handwriting model: {msg}"),
            Error::Run(msg) => write!(f, "handwriting inference failed: {msg}"),
        }
    }
}

#[cfg(feature = "inference")]
impl std::error::Error for Error {}

#[cfg(feature = "inference")]
struct LoadedModel {
    model: Model,
    dict: Vec<String>,
    pool: Arc<ThreadPool>,
}

/// Thread-safe lazy handwriting recognizer.
///
/// Supports loading from a file path or raw ONNX bytes, cheap generation-based
/// cancellation from the UI thread without blocking on inference, and complete
/// memory release via [`Recognizer::unload`].
#[cfg(feature = "inference")]
pub struct Recognizer {
    inner: Mutex<Option<LoadedModel>>,
    latest_generation: AtomicU64,
}

#[cfg(feature = "inference")]
impl Default for Recognizer {
    fn default() -> Self {
        Self::new_unloaded()
    }
}

#[cfg(feature = "inference")]
impl Recognizer {
    /// Create an unloaded recognizer (allocates no model memory).
    pub fn new_unloaded() -> Self {
        Self {
            inner: Mutex::new(None),
            latest_generation: AtomicU64::new(0),
        }
    }

    /// Load a self-contained ONNX model from disk.
    pub fn load_file<P: AsRef<Path>>(path: P) -> Result<Self, Error> {
        let loaded = load_model_from_file(path.as_ref())?;
        Ok(Self {
            inner: Mutex::new(Some(loaded)),
            latest_generation: AtomicU64::new(0),
        })
    }

    /// Load a self-contained ONNX model from an owned byte buffer.
    pub fn load_bytes(bytes: Vec<u8>) -> Result<Self, Error> {
        let loaded = load_model_from_bytes(bytes)?;
        Ok(Self {
            inner: Mutex::new(Some(loaded)),
            latest_generation: AtomicU64::new(0),
        })
    }

    /// Replace/load the model in place from disk.
    pub fn reload_file<P: AsRef<Path>>(&self, path: P) -> Result<(), Error> {
        let loaded = load_model_from_file(path.as_ref())?;
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(loaded);
        Ok(())
    }

    /// Replace/load the model in place from bytes.
    pub fn reload_bytes(&self, bytes: Vec<u8>) -> Result<(), Error> {
        let loaded = load_model_from_bytes(bytes)?;
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(loaded);
        Ok(())
    }

    /// Returns whether a model is currently resident in memory.
    pub fn is_loaded(&self) -> bool {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.is_some()
    }

    /// Release the model, dictionary, and thread pool back to the allocator.
    pub fn unload(&self) {
        self.cancel();
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        *guard = None;
    }

    /// Cheap non-blocking cancellation: bumps and returns the new generation.
    /// Any recognition running with an older generation token is discarded.
    pub fn cancel(&self) -> u64 {
        self.latest_generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// Ensure the recognizer's latest generation is at least `generation`.
    pub fn advance_generation(&self, generation: u64) {
        self.latest_generation
            .fetch_max(generation, Ordering::AcqRel);
    }

    pub fn current_generation(&self) -> u64 {
        self.latest_generation.load(Ordering::Acquire)
    }

    fn is_cancelled(&self, generation: Option<u64>) -> bool {
        match generation {
            Some(g) => self.latest_generation.load(Ordering::Acquire) > g,
            None => false,
        }
    }

    /// Recognize strokes and return up to `options.max_candidates` (max 10)
    /// candidates, best first, deduplicated and filtered.
    pub fn recognize(
        &self,
        strokes: &[&[(f32, f32)]],
        options: &RecognizeOptions,
    ) -> Result<Vec<Candidate>, Error> {
        match self.recognize_cancellable(strokes, options)? {
            RecognizeOutcome::Candidates(c) => Ok(c),
            RecognizeOutcome::Cancelled => Ok(Vec::new()),
        }
    }

    /// Same as [`Recognizer::recognize`], distinguishing cancellation from empty output.
    pub fn recognize_cancellable(
        &self,
        strokes: &[&[(f32, f32)]],
        options: &RecognizeOptions,
    ) -> Result<RecognizeOutcome, Error> {
        if let Some(g) = options.generation {
            self.advance_generation(g);
        }
        if self.is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let Some(input_img) = raster::rasterize_strokes(strokes, options.area_width, options.area_height) else {
            return Ok(RecognizeOutcome::Candidates(Vec::new()));
        };

        if self.is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let Some(loaded) = guard.as_ref() else {
            return Err(Error::NotLoaded);
        };

        if self.is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let input_tensor =
            NdTensor::from_data([1, 3, raster::INPUT_HEIGHT, input_img.width], input_img.data);
        let run_opts = RunOptions::default().with_thread_pool(Some(Arc::clone(&loaded.pool)));
        let output = loaded
            .model
            .run_one(input_tensor.view().into(), Some(run_opts))
            .map_err(|e| Error::Run(e.to_string()))?;

        if self.is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let logits: NdTensor<f32, 3> = output
            .try_into()
            .map_err(|e| Error::Run(format!("unexpected output tensor: {e}")))?;
        let [_, steps, num_classes] = logits.shape();
        let data = logits
            .data()
            .ok_or_else(|| Error::Run("non-contiguous output tensor".into()))?;

        let max_candidates = if options.max_candidates == 0 {
            DEFAULT_MAX_CANDIDATES
        } else {
            options.max_candidates.min(MAX_CANDIDATES_LIMIT)
        };

        // Decode a small superset so filtering and simplified-first promotion
        // still yield up to `max_candidates` clean results.
        let raw = ctc::ctc_beam_decode(data, steps, num_classes, &loaded.dict, 24);
        let candidates = postprocess_candidates(raw, max_candidates, options.prefer_simplified);

        if self.is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }
        Ok(RecognizeOutcome::Candidates(candidates))
    }

    /// Convenience helper accepting flat `[x0, y0, x1, y1, ...]` and per-stroke
    /// point counts (used by JNI and C FFI).
    pub fn recognize_flat(
        &self,
        points_xy: &[f32],
        stroke_lengths: &[u32],
        options: &RecognizeOptions,
    ) -> Result<RecognizeOutcome, Error> {
        let total_points: usize = stroke_lengths.iter().map(|&n| n as usize).sum();
        if points_xy.len() < total_points.saturating_mul(2) {
            return Err(Error::Run("points_xy shorter than stroke_lengths sum".into()));
        }
        let mut owned_strokes: Vec<Vec<(f32, f32)>> = Vec::with_capacity(stroke_lengths.len());
        let mut offset = 0usize;
        for &len in stroke_lengths {
            let n = len as usize;
            let mut stroke = Vec::with_capacity(n);
            for _ in 0..n {
                stroke.push((points_xy[offset], points_xy[offset + 1]));
                offset += 2;
            }
            owned_strokes.push(stroke);
        }
        let slices: Vec<&[(f32, f32)]> = owned_strokes.iter().map(|s| s.as_slice()).collect();
        self.recognize_cancellable(&slices, options)
    }
}

#[cfg(feature = "inference")]
fn postprocess_candidates(
    raw: Vec<ctc::DecodedHypothesis>,
    max_candidates: usize,
    prefer_simplified: bool,
) -> Vec<Candidate> {
    let mut seen = HashSet::with_capacity(raw.len());
    let mut out: Vec<Candidate> = Vec::with_capacity(raw.len());
    for hyp in raw {
        if !filter::is_valid_candidate(&hyp.text) {
            continue;
        }
        if seen.insert(hyp.text.clone()) {
            out.push(Candidate {
                text: hyp.text,
                score: hyp.score.clamp(0.0, 1.0),
            });
        }
    }
    if prefer_simplified {
        simp::prefer_simplified_in_place(&mut out);
    }
    out.truncate(max_candidates);
    out
}

#[cfg(feature = "inference")]
fn build_loaded_model(model: Model) -> Result<LoadedModel, Error> {
    let raw_dict = model
        .metadata()
        .get("keytao_dict")
        .ok_or(Error::MissingDictionary)?;
    let mut dict = Vec::with_capacity(raw_dict.lines().count() + 2);
    dict.push(String::new()); // index 0 = CTC blank
    for line in raw_dict.split('\n') {
        dict.push(line.to_string());
    }
    dict.push(" ".to_string()); // trailing space token used by PP-OCRv6
    if dict.len() < 10 {
        return Err(Error::InvalidModel("character dictionary is too small".into()));
    }
    let pool = Arc::new(ThreadPool::with_num_threads(1));
    Ok(LoadedModel { model, dict, pool })
}

#[cfg(feature = "inference")]
fn model_options() -> ModelOptions {
    let mut opts = ModelOptions::with_all_ops();
    opts.prepack_weights(false);
    opts
}

#[cfg(feature = "inference")]
fn load_model_from_file(path: &Path) -> Result<LoadedModel, Error> {
    let model = model_options()
        .load_file(path)
        .map_err(|e| Error::Load(e.to_string()))?;
    build_loaded_model(model)
}

#[cfg(feature = "inference")]
fn load_model_from_bytes(bytes: Vec<u8>) -> Result<LoadedModel, Error> {
    let model = model_options()
        .load(bytes)
        .map_err(|e| Error::Load(e.to_string()))?;
    build_loaded_model(model)
}

#[cfg(all(test, feature = "inference"))]
mod tests {
    use super::*;

    #[test]
    fn postprocess_filters_deduplicates_prefers_simplified_and_caps_at_10() {
        let mut raw = vec![
            ctc::DecodedHypothesis { text: " ".into(), score: 0.99 },
            ctc::DecodedHypothesis { text: "┌".into(), score: 0.98 },
            ctc::DecodedHypothesis { text: "謝".into(), score: 0.92 },
            ctc::DecodedHypothesis { text: "谢".into(), score: 0.87 },
            ctc::DecodedHypothesis { text: "谢".into(), score: 0.50 },
        ];
        for i in 0..12 {
            raw.push(ctc::DecodedHypothesis {
                text: format!("{i}"),
                score: 0.40 - i as f32 * 0.01,
            });
        }
        let res = postprocess_candidates(raw, 10, true);
        assert_eq!(res.len(), 10);
        assert_eq!(res[0].text, "谢");
        assert_eq!(res[1].text, "謝");
        assert_eq!(res[2].text, "0");
    }

    #[test]
    fn unloaded_recognizer_reports_not_loaded_and_cancel_advances_generation() {
        let rec = Recognizer::new_unloaded();
        assert!(!rec.is_loaded());
        let g = rec.cancel();
        assert_eq!(g, 1);
        let stroke = [(10.0f32, 10.0), (50.0, 50.0)];
        let err = rec.recognize(&[&stroke], &RecognizeOptions::default()).unwrap_err();
        assert!(matches!(err, Error::NotLoaded));
    }

    #[test]
    fn cancelled_generation_returns_cancelled_without_needing_model() {
        let rec = Recognizer::new_unloaded();
        let g1 = rec.cancel();
        let _g2 = rec.cancel();
        let stroke = [(10.0f32, 10.0), (50.0, 50.0)];
        let opts = RecognizeOptions {
            generation: Some(g1),
            ..Default::default()
        };
        let out = rec.recognize_cancellable(&[&stroke], &opts).unwrap();
        assert!(matches!(out, RecognizeOutcome::Cancelled));
    }

    #[test]
    fn committed_tiny_model_loads_recognizes_and_unloads() {
        let model_path = Path::new(env!("CARGO_MANIFEST_DIR")).join("models/ppocrv6-tiny.onnx");
        let rec = Recognizer::load_file(&model_path).expect("load committed tiny model");
        assert!(rec.is_loaded());

        // Draw "十" (horizontal + vertical stroke) in 300x180 writing area.
        let h = [(80.0f32, 90.0), (220.0, 90.0)];
        let v = [(150.0f32, 25.0), (150.0, 155.0)];
        let opts = RecognizeOptions {
            area_width: 300.0,
            area_height: 180.0,
            max_candidates: 10,
            prefer_simplified: true,
            generation: None,
        };
        let cands = rec.recognize(&[&h, &v], &opts).expect("recognize 十");
        assert!(!cands.is_empty());
        assert!(cands.len() <= 10);
        assert!(
            cands.iter().take(3).any(|c| c.text == "十" || c.text == "+"),
            "expected 十 or + in top-3, got {cands:?}"
        );

        // Draw "一" (single horizontal stroke).
        let one = [(70.0f32, 90.0), (230.0, 90.0)];
        let cands_one = rec.recognize(&[&one], &opts).expect("recognize 一");
        assert!(
            cands_one.iter().take(3).any(|c| c.text == "一" || c.text == "-"),
            "expected 一 or - in top-3, got {cands_one:?}"
        );

        // Flat-array path matches slice path.
        let flat_pts = [80.0f32, 90.0, 220.0, 90.0, 150.0, 25.0, 150.0, 155.0];
        let flat_lens = [2u32, 2u32];
        let flat_res = rec.recognize_flat(&flat_pts, &flat_lens, &opts).unwrap();
        match flat_res {
            RecognizeOutcome::Candidates(c) => assert_eq!(c, cands),
            RecognizeOutcome::Cancelled => panic!("unexpected cancel"),
        }

        // Unload drops model cleanly; reload from bytes works.
        rec.unload();
        assert!(!rec.is_loaded());
        assert!(matches!(rec.recognize(&[&h, &v], &opts), Err(Error::NotLoaded)));

        let bytes = std::fs::read(&model_path).unwrap();
        rec.reload_bytes(bytes).expect("reload from bytes");
        assert!(rec.is_loaded());
        let again = rec.recognize(&[&h, &v], &opts).unwrap();
        assert_eq!(again, cands);
    }
}
