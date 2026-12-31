//! Offline Chinese/multilingual handwriting recognition on PP-OCRv6 + rten.
//!
//! Zero dependency on librime. Designed for lazy loading on the first stroke
//! and non-blocking memory reclamation via [`Recognizer::unload`].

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

use std::sync::atomic::{AtomicU64, Ordering};

#[cfg(feature = "inference")]
use std::collections::HashSet;
#[cfg(feature = "inference")]
use std::fmt;
#[cfg(feature = "inference")]
use std::io::Read;
#[cfg(feature = "inference")]
use std::path::Path;
#[cfg(feature = "inference")]
use std::sync::{Arc, Mutex, OnceLock};

#[cfg(feature = "inference")]
use rten::{Model, ModelOptions, RunOptions, ThreadPool};
#[cfg(feature = "inference")]
use rten_tensor::prelude::*;
#[cfg(feature = "inference")]
use rten_tensor::NdTensor;
use serde::{Deserialize, Serialize};

pub use model_spec::{
    android_models_dir, current_platform_model, ios_models_dir, sha256_file_hex,
    verify_installed_file, ModelDescriptor, ModelSpec, MODELS_DIR_NAME, SMALL_MODEL, TINY_MODEL,
};
pub use session::{
    parse_candidates_json, Session, SessionEffect, SessionPhase, SessionResponse, SessionState,
    CERTAIN_PAUSE_MS, PENDING_KEY_WAIT_TIMEOUT_MS, UNCERTAIN_PAUSE_MS,
};

pub const DEFAULT_MAX_CANDIDATES: usize = 10;

/// Single process-wide monotonic generation counter shared by every [`Session`]
/// and [`Recognizer`]. Every new session and state-changing stroke event takes
/// a strictly newer token; [`Recognizer::unload`] never moves it.
static GLOBAL_GENERATION: AtomicU64 = AtomicU64::new(0);

/// Allocate and return the next process-wide handwriting generation token.
pub fn next_generation() -> u64 {
    GLOBAL_GENERATION.fetch_add(1, Ordering::AcqRel) + 1
}

/// Return the latest allocated process-wide handwriting generation token.
pub fn current_generation() -> u64 {
    GLOBAL_GENERATION.load(Ordering::Acquire)
}

#[cfg(test)]
static TEST_GEN_RWLOCK: std::sync::RwLock<()> = std::sync::RwLock::new(());

#[cfg(test)]
pub(crate) fn test_generation_shared() -> std::sync::RwLockReadGuard<'static, ()> {
    TEST_GEN_RWLOCK.read().unwrap_or_else(|e| e.into_inner())
}

#[cfg(test)]
pub(crate) fn test_generation_exclusive() -> std::sync::RwLockWriteGuard<'static, ()> {
    TEST_GEN_RWLOCK.write().unwrap_or_else(|e| e.into_inner())
}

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
    /// Optional generation token from [`Session`]; if the process-wide counter
    /// has moved past `g`, the run bails out early and returns `Cancelled`.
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
static SHARED_POOL: OnceLock<Arc<ThreadPool>> = OnceLock::new();

/// Single reusable 1-thread pool used for both loading and inference.
#[cfg(feature = "inference")]
fn shared_thread_pool() -> Arc<ThreadPool> {
    Arc::clone(SHARED_POOL.get_or_init(|| Arc::new(ThreadPool::with_num_threads(1))))
}

#[cfg(feature = "inference")]
struct LoadedModel {
    model: Model,
    dict: Vec<String>,
}

/// Thread-safe lazy handwriting recognizer.
///
/// Supports loading from a file path or raw ONNX bytes, generation-based
/// cancellation via the process-wide counter owned by [`Session`], and
/// non-blocking memory release via [`Recognizer::unload`].
#[cfg(feature = "inference")]
pub struct Recognizer {
    inner: Mutex<Option<Arc<Mutex<LoadedModel>>>>,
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
        }
    }

    /// Load a self-contained ONNX model from disk.
    pub fn load_file<P: AsRef<Path>>(path: P) -> Result<Self, Error> {
        let loaded = load_model_from_file(path.as_ref())?;
        Ok(Self {
            inner: Mutex::new(Some(Arc::new(Mutex::new(loaded)))),
        })
    }

    /// Load a self-contained ONNX model from an owned byte buffer.
    pub fn load_bytes(bytes: Vec<u8>) -> Result<Self, Error> {
        let loaded = load_model_from_bytes(bytes)?;
        Ok(Self {
            inner: Mutex::new(Some(Arc::new(Mutex::new(loaded)))),
        })
    }

    /// Replace/load the model in place from disk without blocking on inference.
    pub fn reload_file<P: AsRef<Path>>(&self, path: P) -> Result<(), Error> {
        let loaded = Arc::new(Mutex::new(load_model_from_file(path.as_ref())?));
        let old = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.replace(loaded)
        };
        drop(old);
        Ok(())
    }

    /// Replace/load the model in place from bytes without blocking on inference.
    pub fn reload_bytes(&self, bytes: Vec<u8>) -> Result<(), Error> {
        let loaded = Arc::new(Mutex::new(load_model_from_bytes(bytes)?));
        let old = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.replace(loaded)
        };
        drop(old);
        Ok(())
    }

    /// Returns whether a model is currently resident in memory.
    pub fn is_loaded(&self) -> bool {
        let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.is_some()
    }

    /// Detach the model immediately without blocking on any in-flight recognition.
    ///
    /// If an inference is running on a worker thread, it holds its own `Arc`
    /// clone, finishes on its own, and frees the model when it drops.
    /// Never advances the process-wide generation counter.
    pub fn unload(&self) {
        let old = {
            let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.take()
        };
        drop(old);
    }

    fn is_cancelled(generation: Option<u64>) -> bool {
        match generation {
            Some(g) => current_generation() > g,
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
        if Self::is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let Some(input_img) =
            raster::rasterize_strokes(strokes, options.area_width, options.area_height)
        else {
            return Ok(RecognizeOutcome::Candidates(Vec::new()));
        };

        if Self::is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let loaded_arc = {
            let guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            guard.as_ref().map(Arc::clone)
        };
        let Some(loaded_arc) = loaded_arc else {
            return Err(Error::NotLoaded);
        };

        if Self::is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let loaded = loaded_arc.lock().unwrap_or_else(|e| e.into_inner());
        if Self::is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let input_tensor =
            NdTensor::from_data([1, 3, raster::INPUT_HEIGHT, input_img.width], input_img.data);
        let run_opts = RunOptions::default().with_thread_pool(Some(shared_thread_pool()));
        let output = loaded
            .model
            .run_one(input_tensor.view().into(), Some(run_opts))
            .map_err(|e| Error::Run(e.to_string()))?;

        if Self::is_cancelled(options.generation) {
            return Ok(RecognizeOutcome::Cancelled);
        }

        let logits: NdTensor<f32, 3> = output
            .try_into()
            .map_err(|e| Error::InvalidModel(format!("unexpected output tensor: {e}")))?;
        let [batch, steps, num_classes] = logits.shape();
        if batch != 1 {
            return Err(Error::InvalidModel(format!(
                "unexpected output batch size: {batch}"
            )));
        }
        if steps == 0 {
            return Err(Error::InvalidModel(
                "output tensor has zero time steps".into(),
            ));
        }
        if num_classes != loaded.dict.len() {
            return Err(Error::InvalidModel(format!(
                "output class count {num_classes} does not match dictionary size {}",
                loaded.dict.len()
            )));
        }
        let expected_len = steps
            .checked_mul(num_classes)
            .ok_or_else(|| Error::InvalidModel("output tensor dimensions overflow".into()))?;
        let data = logits
            .data()
            .ok_or_else(|| Error::Run("non-contiguous output tensor".into()))?;
        if data.len() < expected_len {
            return Err(Error::InvalidModel(format!(
                "output tensor data length {} smaller than expected {expected_len}",
                data.len()
            )));
        }

        let max_candidates = if options.max_candidates == 0 {
            DEFAULT_MAX_CANDIDATES
        } else {
            options.max_candidates.min(DEFAULT_MAX_CANDIDATES)
        };

        // Decode a small superset so filtering and simplified-first promotion
        // still yield up to `max_candidates` clean results.
        let raw = ctc::ctc_beam_decode(data, steps, num_classes, &loaded.dict, 24);
        drop(loaded);
        let candidates = postprocess_candidates(raw, max_candidates, options.prefer_simplified);

        if Self::is_cancelled(options.generation) {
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
        let total_points: usize = stroke_lengths
            .iter()
            .try_fold(0usize, |acc, &n| {
                let n = usize::try_from(n).ok()?;
                acc.checked_add(n)
            })
            .ok_or_else(|| Error::Run("stroke_lengths sum overflow".into()))?;
        let needed_floats = total_points
            .checked_mul(2)
            .ok_or_else(|| Error::Run("points_xy length overflow".into()))?;
        if points_xy.len() < needed_floats {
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
        if !hyp.score.is_finite() || !filter::is_valid_candidate(&hyp.text) {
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
        return Err(Error::InvalidModel(
            "character dictionary is too small".into(),
        ));
    }
    Ok(LoadedModel { model, dict })
}

#[cfg(feature = "inference")]
const KTHW_MAGIC: [u8; 8] = *b"KTHW\x01\x00\x00\x00";
#[cfg(feature = "inference")]
const EXTERNAL_DATA_NAME: &str = "w.data";
#[cfg(feature = "inference")]
const MAX_GRAPH_BYTES: usize = 16 * 1024 * 1024;
#[cfg(feature = "inference")]
const MAX_EXT_BYTES: usize = 64 * 1024 * 1024;
#[cfg(feature = "inference")]
const MAX_TENSOR_COUNT: usize = 4096;

#[cfg(feature = "inference")]
fn model_options() -> ModelOptions {
    let mut opts = ModelOptions::with_all_ops();
    opts.prepack_weights(false);
    // Optimizer stays off so rten never initializes its multi-core global pool;
    // quantized weights are expanded once into `external_data` on load.
    opts.enable_optimization(false);
    opts
}

#[cfg(feature = "inference")]
fn load_kthw_after_magic<R: Read>(reader: &mut R, mut left: u64) -> Result<Model, Error> {
    // Every length is checked against the bytes the file still has before memory is taken
    // for it: a short damaged file must not cost the iPhone keyboard its memory limit.
    let mut need = |bytes: u64| {
        left = left
            .checked_sub(bytes)
            .ok_or_else(|| Error::InvalidModel("model file is too short".into()))?;
        Ok::<u64, Error>(left)
    };
    need(16)?;
    let mut hdr = [0u8; 16];
    reader
        .read_exact(&mut hdr)
        .map_err(|_| Error::InvalidModel("truncated model header".into()))?;
    let graph_len = u32::from_le_bytes(hdr[0..4].try_into().unwrap()) as usize;
    let tensor_count = u32::from_le_bytes(hdr[4..8].try_into().unwrap()) as usize;
    let ext_bytes_u64 = u64::from_le_bytes(hdr[8..16].try_into().unwrap());
    if graph_len == 0 || graph_len > MAX_GRAPH_BYTES {
        return Err(Error::InvalidModel("invalid graph length".into()));
    }
    if tensor_count > MAX_TENSOR_COUNT {
        return Err(Error::InvalidModel("too many weight tensors".into()));
    }
    if ext_bytes_u64 > MAX_EXT_BYTES as u64 || ext_bytes_u64 % 4 != 0 {
        return Err(Error::InvalidModel("invalid external weight size".into()));
    }
    let ext_bytes = ext_bytes_u64 as usize;
    // Each 4-byte weight comes from at least one byte of the file.
    if ext_bytes_u64 > need(graph_len as u64)?.saturating_mul(4) {
        return Err(Error::InvalidModel("model file is too short".into()));
    }

    let mut graph_bytes = vec![0u8; graph_len];
    reader
        .read_exact(&mut graph_bytes)
        .map_err(|_| Error::InvalidModel("truncated model graph".into()))?;

    let mut ext_buf = vec![0u8; ext_bytes];
    let mut chunk = [0u8; 8192];
    let mut scales: Vec<f32> = Vec::new();
    let mut scale_buf = [0u8; 4];

    let mut expected_offset = 0;
    for _ in 0..tensor_count {
        need(20)?;
        let mut rec = [0u8; 20];
        reader
            .read_exact(&mut rec)
            .map_err(|_| Error::InvalidModel("truncated tensor header".into()))?;
        let ext_offset_u64 = u64::from_le_bytes(rec[0..8].try_into().unwrap());
        let outer = u32::from_le_bytes(rec[8..12].try_into().unwrap()) as usize;
        let axis_dim = u32::from_le_bytes(rec[12..16].try_into().unwrap()) as usize;
        let inner = u32::from_le_bytes(rec[16..20].try_into().unwrap()) as usize;
        if outer == 0 || axis_dim == 0 || inner == 0 || ext_offset_u64 % 4 != 0 {
            return Err(Error::InvalidModel("invalid tensor dimensions".into()));
        }
        let elems = outer
            .checked_mul(axis_dim)
            .and_then(|n| n.checked_mul(inner))
            .ok_or_else(|| Error::InvalidModel("tensor size overflow".into()))?;
        let byte_len = elems
            .checked_mul(4)
            .ok_or_else(|| Error::InvalidModel("tensor byte length overflow".into()))?;
        let offset = usize::try_from(ext_offset_u64)
            .ok()
            .ok_or_else(|| Error::InvalidModel("tensor offset overflow".into()))?;
        let end = offset
            .checked_add(byte_len)
            .ok_or_else(|| Error::InvalidModel("tensor offset overflow".into()))?;
        if offset != expected_offset || end > ext_buf.len() {
            return Err(Error::InvalidModel("tensor out of bounds".into()));
        }
        expected_offset = end;
        need(axis_dim as u64 * 4 + elems as u64)?;

        scales.clear();
        scales.reserve(axis_dim);
        for _ in 0..axis_dim {
            reader
                .read_exact(&mut scale_buf)
                .map_err(|_| Error::InvalidModel("truncated tensor scales".into()))?;
            let s = f32::from_le_bytes(scale_buf);
            if !s.is_finite() {
                return Err(Error::InvalidModel("non-finite tensor scale".into()));
            }
            scales.push(s);
        }

        let mut dst = offset;
        if inner == 1 {
            for _ in 0..outer {
                let mut c = 0;
                while c < axis_dim {
                    let take = (axis_dim - c).min(chunk.len());
                    reader
                        .read_exact(&mut chunk[..take])
                        .map_err(|_| Error::InvalidModel("truncated tensor weights".into()))?;
                    for (k, &b) in chunk[..take].iter().enumerate() {
                        let val = (b as i8 as f32) * scales[c + k];
                        ext_buf[dst..dst + 4].copy_from_slice(&val.to_le_bytes());
                        dst += 4;
                    }
                    c += take;
                }
            }
        } else {
            for _ in 0..outer {
                for &scale in &scales {
                    let mut rem = inner;
                    while rem > 0 {
                        let take = rem.min(chunk.len());
                        reader
                            .read_exact(&mut chunk[..take])
                            .map_err(|_| Error::InvalidModel("truncated tensor weights".into()))?;
                        for &b in &chunk[..take] {
                            let val = (b as i8 as f32) * scale;
                            ext_buf[dst..dst + 4].copy_from_slice(&val.to_le_bytes());
                            dst += 4;
                        }
                        rem -= take;
                    }
                }
            }
        }
    }

    if expected_offset != ext_buf.len() {
        return Err(Error::InvalidModel("missing weight tensors".into()));
    }

    let mut trailing = [0u8; 1];
    if reader
        .read(&mut trailing)
        .map_err(|e| Error::Load(e.to_string()))?
        != 0
    {
        return Err(Error::InvalidModel("unexpected trailing model bytes".into()));
    }

    let mut opts = model_options();
    opts.external_data(EXTERNAL_DATA_NAME, ext_buf);
    opts.load(graph_bytes)
        .map_err(|e| Error::Load(e.to_string()))
}

#[cfg(feature = "inference")]
fn load_model_from_file(path: &Path) -> Result<LoadedModel, Error> {
    let file = std::fs::File::open(path).map_err(|e| Error::Load(e.to_string()))?;
    let len = file
        .metadata()
        .map_err(|e| Error::Load(e.to_string()))?
        .len();
    let mut reader = std::io::BufReader::new(file);
    let mut magic = [0u8; 8];
    let is_kthw = matches!(reader.read_exact(&mut magic), Ok(()) if magic == KTHW_MAGIC);
    let model = if is_kthw {
        load_kthw_after_magic(&mut reader, len.saturating_sub(KTHW_MAGIC.len() as u64))?
    } else {
        drop(reader);
        model_options()
            .load_file(path)
            .map_err(|e| Error::Load(e.to_string()))?
    };
    build_loaded_model(model)
}

#[cfg(feature = "inference")]
fn load_model_from_bytes(bytes: Vec<u8>) -> Result<LoadedModel, Error> {
    let model = if bytes.starts_with(&KTHW_MAGIC) {
        let mut cursor = &bytes[KTHW_MAGIC.len()..];
        let left = cursor.len() as u64;
        load_kthw_after_magic(&mut cursor, left)?
    } else {
        model_options()
            .load(bytes)
            .map_err(|e| Error::Load(e.to_string()))?
    };
    build_loaded_model(model)
}

#[cfg(all(test, feature = "inference"))]
mod tests {
    use super::*;

    fn tiny_model_path() -> std::path::PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("models/ppocrv6-tiny.kthw")
    }

    fn small_model_path() -> std::path::PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("models/ppocrv6-small.kthw")
    }

    fn pb_varint(mut v: u64, out: &mut Vec<u8>) {
        loop {
            let mut b = (v & 0x7f) as u8;
            v >>= 7;
            if v != 0 {
                b |= 0x80;
            }
            out.push(b);
            if v == 0 {
                break;
            }
        }
    }
    fn pb_bytes(field: u32, data: &[u8], out: &mut Vec<u8>) {
        pb_varint(((field as u64) << 3) | 2, out);
        pb_varint(data.len() as u64, out);
        out.extend_from_slice(data);
    }
    fn pb_int(field: u32, v: u64, out: &mut Vec<u8>) {
        pb_varint((field as u64) << 3, out);
        pb_varint(v, out);
    }

    fn make_constant_3d_onnx(dims: [i64; 3], dict_len: usize) -> Vec<u8> {
        let make_type = |elem_type: u64, dims: &[i64]| {
            let mut shape = Vec::new();
            for &d in dims {
                let mut dim = Vec::new();
                if d >= 0 {
                    pb_int(1, d as u64, &mut dim);
                } else {
                    pb_bytes(2, b"W", &mut dim);
                }
                pb_bytes(1, &dim, &mut shape);
            }
            let mut ttype = Vec::new();
            pb_int(1, elem_type, &mut ttype);
            pb_bytes(2, &shape, &mut ttype);
            let mut tp = Vec::new();
            pb_bytes(1, &ttype, &mut tp);
            tp
        };
        let mut inp = Vec::new();
        pb_bytes(1, b"x", &mut inp);
        pb_bytes(2, &make_type(1, &[1, 3, 48, -1]), &mut inp);

        let mut outp = Vec::new();
        pb_bytes(1, b"y", &mut outp);
        pb_bytes(2, &make_type(1, &dims), &mut outp);

        let mut tensor = Vec::new();
        for d in dims {
            pb_int(1, d as u64, &mut tensor);
        }
        pb_int(2, 1, &mut tensor);
        let elem_count = dims.iter().map(|&d| d.max(0) as usize).product::<usize>();
        if elem_count > 0 {
            let mut raw = Vec::with_capacity(elem_count * 4);
            for _ in 0..elem_count {
                raw.extend_from_slice(&0.1f32.to_le_bytes());
            }
            pb_bytes(9, &raw, &mut tensor);
        }

        let mut attr = Vec::new();
        pb_bytes(1, b"value", &mut attr);
        pb_bytes(5, &tensor, &mut attr);
        pb_int(20, 4, &mut attr);

        let mut node = Vec::new();
        pb_bytes(2, b"y", &mut node);
        pb_bytes(4, b"Constant", &mut node);
        pb_bytes(5, &attr, &mut node);

        let mut graph = Vec::new();
        pb_bytes(1, &node, &mut graph);
        pb_bytes(2, b"g", &mut graph);
        pb_bytes(11, &inp, &mut graph);
        pb_bytes(12, &outp, &mut graph);

        let mut opset = Vec::new();
        pb_int(2, 13, &mut opset);

        let mut model = Vec::new();
        pb_int(1, 7, &mut model);
        pb_bytes(7, &graph, &mut model);
        pb_bytes(8, &opset, &mut model);

        let dict: String = (0..dict_len)
            .map(|i| format!("c{i}"))
            .collect::<Vec<_>>()
            .join("\n");
        let mut prop = Vec::new();
        pb_bytes(1, b"keytao_dict", &mut prop);
        pb_bytes(2, dict.as_bytes(), &mut prop);
        pb_bytes(14, &prop, &mut model);
        model
    }

    #[test]
    fn postprocess_filters_deduplicates_prefers_simplified_and_caps_at_10() {
        let mut raw = vec![
            ctc::DecodedHypothesis {
                text: " ".into(),
                score: 0.99,
            },
            ctc::DecodedHypothesis {
                text: "┌".into(),
                score: 0.98,
            },
            ctc::DecodedHypothesis {
                text: "謝".into(),
                score: 0.92,
            },
            ctc::DecodedHypothesis {
                text: "谢".into(),
                score: 0.87,
            },
            ctc::DecodedHypothesis {
                text: "谢".into(),
                score: 0.50,
            },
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
    fn unloaded_recognizer_reports_not_loaded_and_stale_generation_cancels() {
        let _guard = test_generation_exclusive();
        let rec = Recognizer::new_unloaded();
        assert!(!rec.is_loaded());
        let stroke = [(10.0f32, 10.0), (50.0, 50.0)];
        let err = rec
            .recognize(&[&stroke], &RecognizeOptions::default())
            .unwrap_err();
        assert!(matches!(err, Error::NotLoaded));

        let g1 = next_generation();
        let _g2 = next_generation();
        let opts = RecognizeOptions {
            generation: Some(g1),
            ..Default::default()
        };
        let out = rec.recognize_cancellable(&[&stroke], &opts).unwrap();
        assert!(matches!(out, RecognizeOutcome::Cancelled));
    }

    /// Review proof 1 (MF-2): Untrusted ONNX with output shape [0, 10, 20] or
    /// mismatched class count must return `Err`, never panic.
    #[test]
    fn untrusted_zero_batch_or_bad_shape_onnx_returns_err_not_panic() {
        let stroke = [(80.0f32, 90.0), (220.0, 90.0)];
        let opts = RecognizeOptions {
            area_width: 300.0,
            area_height: 180.0,
            ..Default::default()
        };

        let zero_batch = Recognizer::load_bytes(make_constant_3d_onnx([0, 10, 20], 18))
            .expect("loads crafted zero-batch onnx");
        assert!(zero_batch.recognize(&[&stroke], &opts).is_err());

        let wrong_classes = Recognizer::load_bytes(make_constant_3d_onnx([1, 4, 15], 18))
            .expect("loads crafted wrong-class onnx");
        assert!(wrong_classes.recognize(&[&stroke], &opts).is_err());

        let zero_steps = Recognizer::load_bytes(make_constant_3d_onnx([1, 0, 20], 18))
            .expect("loads crafted zero-steps onnx");
        assert!(zero_steps.recognize(&[&stroke], &opts).is_err());
    }

    /// Review proof 2 (MF-1): Recreating a `Session` against a reused `Recognizer`
    /// must never cancel subsequent strokes.
    #[test]
    fn new_session_on_reused_recognizer_does_not_cancel_strokes() {
        let _guard = test_generation_exclusive();
        let rec = Recognizer::load_file(tiny_model_path()).unwrap();
        let h = [(80.0f32, 90.0), (220.0, 90.0)];
        let v = [(150.0f32, 25.0), (150.0, 155.0)];

        let mut s1 = Session::new();
        for _ in 0..3 {
            s1.stroke_down();
            let up = s1.stroke_up();
            let out = rec
                .recognize_cancellable(
                    &[&h, &v],
                    &RecognizeOptions {
                        area_width: 300.0,
                        area_height: 180.0,
                        generation: Some(up.state.generation),
                        ..Default::default()
                    },
                )
                .unwrap();
            assert!(matches!(out, RecognizeOutcome::Candidates(ref c) if !c.is_empty()));
        }
        drop(s1);

        let mut s2 = Session::new();
        s2.stroke_down();
        let up = s2.stroke_up();
        let out = rec
            .recognize_cancellable(
                &[&h, &v],
                &RecognizeOptions {
                    area_width: 300.0,
                    area_height: 180.0,
                    generation: Some(up.state.generation),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(
            matches!(out, RecognizeOutcome::Candidates(ref c) if !c.is_empty()),
            "new session stroke must be recognized, got {out:?} (s2.gen={}, global={})",
            up.state.generation,
            current_generation()
        );
    }

    /// Review proof 3 (MF-1): Calling `unload()` twice never advances the
    /// generation counter and must not cancel the next stroke after reload.
    #[test]
    fn double_unload_on_single_session_does_not_cancel_next_stroke() {
        let _guard = test_generation_exclusive();
        let rec = Recognizer::load_file(tiny_model_path()).unwrap();
        let h = [(80.0f32, 90.0), (220.0, 90.0)];
        let v = [(150.0f32, 25.0), (150.0, 155.0)];
        let mut s = Session::new();

        s.stroke_down();
        let up1 = s.stroke_up();
        let _ = rec.recognize_cancellable(
            &[&h],
            &RecognizeOptions {
                area_width: 300.0,
                area_height: 180.0,
                generation: Some(up1.state.generation),
                ..Default::default()
            },
        );

        let gen_before_unload = current_generation();
        rec.unload();
        rec.unload();
        assert_eq!(current_generation(), gen_before_unload);
        rec.reload_file(tiny_model_path()).unwrap();

        s.stroke_down();
        let up2 = s.stroke_up();
        let out = rec
            .recognize_cancellable(
                &[&h, &v],
                &RecognizeOptions {
                    area_width: 300.0,
                    area_height: 180.0,
                    generation: Some(up2.state.generation),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(
            matches!(out, RecognizeOutcome::Candidates(ref c) if !c.is_empty()),
            "stroke after double unload must be recognized, got {out:?} (s.gen={}, global={})",
            up2.state.generation,
            current_generation()
        );
    }

    /// MF-5: Checked sums in `recognize_flat` reject huge stroke_lengths safely.
    #[test]
    fn recognize_flat_rejects_overflowing_or_truncated_stroke_lengths() {
        let rec = Recognizer::new_unloaded();
        let pts = [0.0f32; 4];
        let err = rec
            .recognize_flat(&pts, &[u32::MAX, 1], &RecognizeOptions::default())
            .unwrap_err();
        assert!(matches!(err, Error::Run(_)));
    }

    /// Repair 9: `unload` returns immediately without blocking on a running
    /// recognition, while the running recognition finishes cleanly and drops
    /// the last `Arc` afterwards.
    #[test]
    fn unload_does_not_block_while_recognition_is_running() {
        let rec = Arc::new(Recognizer::load_file(small_model_path()).unwrap());
        // Grab the inner model mutex on a background thread to simulate an in-flight run.
        let model_arc = {
            let guard = rec.inner.lock().unwrap();
            Arc::clone(guard.as_ref().unwrap())
        };
        let (entered_tx, entered_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();

        let worker = std::thread::spawn(move || {
            let _held = model_arc.lock().unwrap();
            entered_tx.send(()).unwrap();
            release_rx.recv().unwrap();
        });

        entered_rx.recv().unwrap();
        let start = std::time::Instant::now();
        rec.unload();
        let elapsed = start.elapsed();
        assert!(!rec.is_loaded());
        assert!(
            elapsed < std::time::Duration::from_millis(50),
            "unload blocked for {elapsed:?} while model was in use"
        );

        release_tx.send(()).unwrap();
        worker.join().unwrap();
    }

    #[test]
    fn committed_models_load_recognize_and_unload() {
        let h = [(80.0f32, 90.0), (220.0, 90.0)];
        let v = [(150.0f32, 25.0), (150.0, 155.0)];
        let opts = RecognizeOptions {
            area_width: 300.0,
            area_height: 180.0,
            max_candidates: 10,
            prefer_simplified: true,
            generation: None,
        };

        for model_path in [tiny_model_path(), small_model_path()] {
            let rec = Recognizer::load_file(&model_path).expect("load committed model");
            assert!(rec.is_loaded());

            let cands = rec.recognize(&[&h, &v], &opts).expect("recognize 十");
            assert!(!cands.is_empty());
            assert!(cands.len() <= 10);
            assert!(
                cands.iter().take(3).any(|c| c.text == "十" || c.text == "+"),
                "expected 十 or + in top-3 for {}, got {cands:?}",
                model_path.display()
            );

            // Flat-array path matches slice path.
            let flat_pts = [80.0f32, 90.0, 220.0, 90.0, 150.0, 25.0, 150.0, 155.0];
            let flat_lens = [2u32, 2u32];
            let flat_res = rec.recognize_flat(&flat_pts, &flat_lens, &opts).unwrap();
            match flat_res {
                RecognizeOutcome::Candidates(c) => assert_eq!(c, cands),
                RecognizeOutcome::Cancelled => panic!("unexpected cancel"),
            }

            rec.unload();
            assert!(!rec.is_loaded());
            assert!(matches!(rec.recognize(&[&h, &v], &opts), Err(Error::NotLoaded)));
        }

        // Reload from bytes works.
        let bytes = std::fs::read(tiny_model_path()).unwrap();
        let rec = Recognizer::new_unloaded();
        rec.reload_bytes(bytes).expect("reload from bytes");
        assert!(rec.is_loaded());
        let one = [(70.0f32, 90.0), (230.0, 90.0)];
        let cands_one = rec.recognize(&[&one], &opts).expect("recognize 一");
        assert!(
            cands_one.iter().take(3).any(|c| c.text == "一" || c.text == "-"),
            "expected 一 or - in top-3, got {cands_one:?}"
        );
    }

    #[test]
    fn untrusted_kthw_headers_and_lengths_return_err_not_panic() {
        // 1. Truncated header
        assert!(Recognizer::load_bytes(b"KTHW\x01\x00\x00\x00\x01\x02".to_vec()).is_err());

        // 2. Huge ext_bytes exceeding cap
        let mut huge = Vec::from(KTHW_MAGIC);
        huge.extend_from_slice(&4u32.to_le_bytes()); // graph_len
        huge.extend_from_slice(&0u32.to_le_bytes()); // tensor_count
        huge.extend_from_slice(&u64::MAX.to_le_bytes()); // ext_bytes
        assert!(Recognizer::load_bytes(huge).is_err());

        // 3. Unaligned ext_bytes
        let mut unaligned = Vec::from(KTHW_MAGIC);
        unaligned.extend_from_slice(&4u32.to_le_bytes());
        unaligned.extend_from_slice(&0u32.to_le_bytes());
        unaligned.extend_from_slice(&6u64.to_le_bytes());
        assert!(Recognizer::load_bytes(unaligned).is_err());

        // 4. Out-of-bounds tensor offset
        let mut oob = Vec::from(KTHW_MAGIC);
        oob.extend_from_slice(&4u32.to_le_bytes());
        oob.extend_from_slice(&1u32.to_le_bytes());
        oob.extend_from_slice(&16u64.to_le_bytes());
        oob.extend_from_slice(&[0u8; 4]); // graph_bytes
        oob.extend_from_slice(&0u64.to_le_bytes()); // offset=0
        oob.extend_from_slice(&1u32.to_le_bytes()); // outer=1
        oob.extend_from_slice(&5u32.to_le_bytes()); // axis=5 -> 20 bytes -> end=20 > 16
        oob.extend_from_slice(&1u32.to_le_bytes()); // inner=1
        assert!(Recognizer::load_bytes(oob).is_err());

        // 5. Non-finite scale
        let mut inf_scale = Vec::from(KTHW_MAGIC);
        inf_scale.extend_from_slice(&4u32.to_le_bytes());
        inf_scale.extend_from_slice(&1u32.to_le_bytes());
        inf_scale.extend_from_slice(&4u64.to_le_bytes());
        inf_scale.extend_from_slice(&[0u8; 4]);
        inf_scale.extend_from_slice(&0u64.to_le_bytes());
        inf_scale.extend_from_slice(&1u32.to_le_bytes());
        inf_scale.extend_from_slice(&1u32.to_le_bytes());
        inf_scale.extend_from_slice(&1u32.to_le_bytes());
        inf_scale.extend_from_slice(&f32::INFINITY.to_le_bytes());
        inf_scale.push(1);
        assert!(Recognizer::load_bytes(inf_scale).is_err());

        // 6. Trailing garbage appended to a real model
        let mut trailing = std::fs::read(tiny_model_path()).unwrap();
        trailing.push(0xaa);
        assert!(Recognizer::load_bytes(trailing).is_err());

        // 7. A short file that promises much is refused by its length, before memory is
        //    taken for the graph (16 MB), the weights (64 MB) or the scales (64 MB).
        for (graph_len, ext_bytes, tensor) in [
            (16 << 20, 0u64, None),
            (4, 64 << 20, None),
            (4, 80, Some(16u32 << 20)),
        ] {
            let mut short = Vec::from(KTHW_MAGIC);
            short.extend_from_slice(&u32::to_le_bytes(graph_len));
            short.extend_from_slice(&u32::from(tensor.is_some()).to_le_bytes());
            short.extend_from_slice(&ext_bytes.to_le_bytes());
            short.extend_from_slice(&[0u8; 4]);
            if let Some(axis_dim) = tensor {
                short.extend_from_slice(&0u64.to_le_bytes());
                for n in [1, axis_dim, 1] {
                    short.extend_from_slice(&n.to_le_bytes());
                }
            }
            let error = Recognizer::load_bytes(short).err().unwrap().to_string();
            assert!(
                error.contains("too short") || error.contains("out of bounds"),
                "{error}"
            );
        }

        // 8. A weight tensor is missing: its zeros would give wrong characters silently
        let mut missing = std::fs::read(tiny_model_path()).unwrap();
        let count = u32::from_le_bytes(missing[12..16].try_into().unwrap());
        missing[12..16].copy_from_slice(&(count - 1).to_le_bytes());
        assert!(Recognizer::load_bytes(missing).is_err());
    }

    #[test]
    fn ctc_inf_blank_never_produces_nan_score_or_null_json() {
        let dict: Vec<String> = (0..20).map(|i| format!("c{i}")).collect();
        let mut probs = vec![0.01f32; 2 * 20];
        probs[0] = f32::INFINITY;
        probs[1] = 0.9;
        probs[20] = f32::NAN;
        probs[22] = 0.8;
        let raw = ctc::ctc_beam_decode(&probs, 2, 20, &dict, 10);
        let cands = postprocess_candidates(raw, 10, true);
        assert!(!cands.is_empty());
        assert!(cands.iter().all(|c| c.score.is_finite()));
        let json = serde_json::to_string(&cands).unwrap();
        assert!(!json.contains("null"));
        assert!(parse_candidates_json(&json).is_ok());
    }
}
