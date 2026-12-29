use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use crate::error::Error;

/// Structure identifier guaranteed by this engine.
pub const STRUCTURE_ID: &str = "sensevoice-small-1";

const GGUF_MAGIC: &[u8; 4] = b"GGUF";
const GGUF_DEFAULT_ALIGNMENT: u64 = 32;
const MAX_STRING_BYTES: u64 = 1024 * 1024;
const MAX_KV_COUNT: u64 = 10_000;
const MAX_TENSOR_COUNT: u64 = 100_000;
const MAX_ARRAY_LEN: u64 = 1_000_000;

// Pinned sensevoice-small-1 structure parameters matching sensevoice-small-q8.gguf.
const EXPECTED_ARCHITECTURE: &str = "sensevoice-small";
const EXPECTED_LFR_M: u32 = 7;
const EXPECTED_LFR_N: u32 = 6;
const EXPECTED_NMEL: u32 = 80;
const EXPECTED_INPUT_SIZE: u32 = EXPECTED_LFR_M * EXPECTED_NMEL; // 560
const EXPECTED_OUTPUT_SIZE: u32 = 512;
const EXPECTED_ATTENTION_HEADS: u32 = 4;
const EXPECTED_NUM_BLOCKS: u32 = 50;
const EXPECTED_TP_BLOCKS: u32 = 20;
const EXPECTED_KERNEL_SIZE: u32 = 11;
const EXPECTED_VOCAB_SIZE: u32 = 25055;
const EXPECTED_BLANK_ID: u32 = 0;
const EXPECTED_QUERY_TOKENS_LEN: usize = 4;
const EXPECTED_EMBED_ROWS: u64 = 16;

// ggml_type numeric values matching vendor/ggml/include/ggml.h
pub(crate) const GGML_TYPE_F32: u32 = 0;
pub(crate) const GGML_TYPE_F16: u32 = 1;
pub(crate) const GGML_TYPE_Q8_0: u32 = 8;

const ALLOWED_F32_ONLY: &[u32] = &[GGML_TYPE_F32];
const ALLOWED_MATRIX_F16_F32: &[u32] = &[GGML_TYPE_F16, GGML_TYPE_F32];
const ALLOWED_MATRIX_Q8_F16_F32: &[u32] = &[GGML_TYPE_Q8_0, GGML_TYPE_F16, GGML_TYPE_F32];

/// Metadata extracted from a validated SenseVoice GGUF model header.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelInfo {
    pub structure_id: String,
    pub architecture: String,
    pub input_size: u32,
    pub output_size: u32,
    pub attention_heads: u32,
    pub num_blocks: u32,
    pub tp_blocks: u32,
    pub kernel_size: u32,
    pub vocab_size: u32,
    pub blank_id: u32,
    pub tensor_count: usize,
    pub file_size: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct ParsedTensor {
    pub name: String,
    pub ggml_type: u32,
    pub dims: Vec<u64>,
    pub abs_offset: u64,
}

#[derive(Debug, Clone)]
pub(crate) struct ParsedModelHeader {
    pub info: ModelInfo,
    pub query_tokens: Vec<i32>,
    pub vocab: Vec<String>,
    pub tensors: Vec<ParsedTensor>,
}

enum KvValue {
    U32(u32),
    Str(String),
    I32Array(Vec<i32>),
    StrArray(Vec<String>),
    Ignored,
}

fn read_u8<R: Read>(r: &mut R) -> Result<u8, Error> {
    let mut b = [0u8; 1];
    r.read_exact(&mut b).map_err(eof_as_invalid)?;
    Ok(b[0])
}

fn read_u32<R: Read>(r: &mut R) -> Result<u32, Error> {
    let mut b = [0u8; 4];
    r.read_exact(&mut b).map_err(eof_as_invalid)?;
    Ok(u32::from_le_bytes(b))
}

fn read_i32<R: Read>(r: &mut R) -> Result<i32, Error> {
    let mut b = [0u8; 4];
    r.read_exact(&mut b).map_err(eof_as_invalid)?;
    Ok(i32::from_le_bytes(b))
}

fn read_u64<R: Read>(r: &mut R) -> Result<u64, Error> {
    let mut b = [0u8; 8];
    r.read_exact(&mut b).map_err(eof_as_invalid)?;
    Ok(u64::from_le_bytes(b))
}

fn skip_bytes<R: Read + Seek>(r: &mut R, n: u64, file_size: u64) -> Result<(), Error> {
    let pos = r.stream_position()?;
    let end = pos
        .checked_add(n)
        .ok_or_else(|| Error::InvalidModel("header offset overflow".into()))?;
    if end > file_size {
        return Err(Error::InvalidModel("truncated GGUF header".into()));
    }
    r.seek(SeekFrom::Start(end))?;
    Ok(())
}

fn eof_as_invalid(err: std::io::Error) -> Error {
    if err.kind() == std::io::ErrorKind::UnexpectedEof {
        Error::InvalidModel("truncated GGUF header".into())
    } else {
        Error::Io(err)
    }
}

fn validate_string_bytes(buf: &[u8]) -> Result<&str, Error> {
    if buf.contains(&0) {
        return Err(Error::InvalidModel("NUL byte in GGUF string".into()));
    }
    std::str::from_utf8(buf).map_err(|_| Error::InvalidModel("non-UTF-8 string in GGUF header".into()))
}

fn read_string_into<R: Read + Seek>(
    r: &mut R,
    file_size: u64,
    buf: &mut Vec<u8>,
) -> Result<(), Error> {
    let len = read_u64(r)?;
    if len > MAX_STRING_BYTES {
        return Err(Error::InvalidModel(format!(
            "GGUF string length {len} exceeds limit"
        )));
    }
    let pos = r.stream_position()?;
    if pos
        .checked_add(len)
        .map(|end| end > file_size)
        .unwrap_or(true)
    {
        return Err(Error::InvalidModel("truncated GGUF string".into()));
    }
    buf.resize(len as usize, 0);
    r.read_exact(buf).map_err(eof_as_invalid)?;
    let _ = validate_string_bytes(buf)?;
    Ok(())
}

fn read_string<R: Read + Seek>(r: &mut R, file_size: u64) -> Result<String, Error> {
    let mut buf = Vec::new();
    read_string_into(r, file_size, &mut buf)?;
    // SAFETY: validate_string_bytes already verified UTF-8.
    Ok(String::from_utf8(buf).expect("validated UTF-8"))
}

fn skip_value<R: Read + Seek>(
    r: &mut R,
    vtype: u32,
    file_size: u64,
    depth: u32,
) -> Result<(), Error> {
    if depth > 4 {
        return Err(Error::InvalidModel("nested GGUF array depth exceeded".into()));
    }
    match vtype {
        0 | 1 | 7 => skip_bytes(r, 1, file_size),
        2 | 3 => skip_bytes(r, 2, file_size),
        4..=6 => skip_bytes(r, 4, file_size),
        10..=12 => skip_bytes(r, 8, file_size),
        8 => {
            let len = read_u64(r)?;
            if len > MAX_STRING_BYTES {
                return Err(Error::InvalidModel("GGUF string length exceeds limit".into()));
            }
            skip_bytes(r, len, file_size)
        }
        9 => {
            let elem_type = read_u32(r)?;
            let count = read_u64(r)?;
            if count > MAX_ARRAY_LEN {
                return Err(Error::InvalidModel(format!(
                    "GGUF array length {count} exceeds limit"
                )));
            }
            match elem_type {
                0 | 1 | 7 => skip_bytes(r, count, file_size),
                2 | 3 => skip_bytes(
                    r,
                    count
                        .checked_mul(2)
                        .ok_or_else(|| Error::InvalidModel("array size overflow".into()))?,
                    file_size,
                ),
                4..=6 => skip_bytes(
                    r,
                    count
                        .checked_mul(4)
                        .ok_or_else(|| Error::InvalidModel("array size overflow".into()))?,
                    file_size,
                ),
                10..=12 => skip_bytes(
                    r,
                    count
                        .checked_mul(8)
                        .ok_or_else(|| Error::InvalidModel("array size overflow".into()))?,
                    file_size,
                ),
                8 | 9 => {
                    for _ in 0..count {
                        skip_value(r, elem_type, file_size, depth + 1)?;
                    }
                    Ok(())
                }
                other => Err(Error::InvalidModel(format!(
                    "unknown GGUF array element type {other}"
                ))),
            }
        }
        other => Err(Error::InvalidModel(format!(
            "unknown GGUF metadata type {other}"
        ))),
    }
}

fn read_kv_value<R: Read + Seek>(
    r: &mut R,
    key: &str,
    vtype: u32,
    file_size: u64,
    need_vocab: bool,
) -> Result<KvValue, Error> {
    match key {
        "general.architecture" | "keytao.structure_id" => {
            if vtype != 8 {
                return Err(Error::InvalidModel(format!("{key} must be a string")));
            }
            Ok(KvValue::Str(read_string(r, file_size)?))
        }
        "general.alignment"
        | "sv.input_size"
        | "sv.output_size"
        | "sv.attention_heads"
        | "sv.num_blocks"
        | "sv.tp_blocks"
        | "sv.kernel_size"
        | "sv.vocab_size"
        | "sv.blank_id" => {
            if vtype != 4 {
                return Err(Error::InvalidModel(format!("{key} must be u32")));
            }
            Ok(KvValue::U32(read_u32(r)?))
        }
        "sv.query_tokens" => {
            if vtype != 9 {
                return Err(Error::InvalidModel("sv.query_tokens must be an array".into()));
            }
            let elem_type = read_u32(r)?;
            let count = read_u64(r)?;
            if elem_type != 5 || count != EXPECTED_QUERY_TOKENS_LEN as u64 {
                return Err(Error::InvalidModel(format!(
                    "sv.query_tokens must be an i32 array of length {EXPECTED_QUERY_TOKENS_LEN}"
                )));
            }
            let mut vals = Vec::with_capacity(count as usize);
            for _ in 0..count {
                vals.push(read_i32(r)?);
            }
            Ok(KvValue::I32Array(vals))
        }
        "sv.vocab" => {
            if vtype != 9 {
                return Err(Error::InvalidModel("sv.vocab must be an array".into()));
            }
            let elem_type = read_u32(r)?;
            let count = read_u64(r)?;
            if elem_type != 8 || count != u64::from(EXPECTED_VOCAB_SIZE) {
                return Err(Error::InvalidModel(format!(
                    "sv.vocab must be a string array of length {EXPECTED_VOCAB_SIZE}"
                )));
            }
            if need_vocab {
                let mut vocab = Vec::with_capacity(count as usize);
                for _ in 0..count {
                    vocab.push(read_string(r, file_size)?);
                }
                Ok(KvValue::StrArray(vocab))
            } else {
                let mut scratch = Vec::new();
                for _ in 0..count {
                    read_string_into(r, file_size, &mut scratch)?;
                }
                Ok(KvValue::U32(count as u32))
            }
        }
        _ if key.starts_with("sv.") => Err(Error::InvalidModel(format!(
            "unexpected SenseVoice metadata key {key}"
        ))),
        _ => {
            skip_value(r, vtype, file_size, 0)?;
            Ok(KvValue::Ignored)
        }
    }
}

fn tensor_nbytes(ggml_type: u32, dims: &[u64]) -> Result<u64, Error> {
    if dims.is_empty() || dims.len() > 4 {
        return Err(Error::InvalidModel("tensor must have 1..=4 dimensions".into()));
    }
    for &d in dims {
        if d == 0 {
            return Err(Error::InvalidModel("tensor dimension cannot be zero".into()));
        }
    }
    let ne0 = dims[0];
    let rows = dims[1..].iter().try_fold(1u64, |acc, &d| acc.checked_mul(d))
        .ok_or_else(|| Error::InvalidModel("tensor element count overflow".into()))?;
    let (blck_size, type_size): (u64, u64) = match ggml_type {
        GGML_TYPE_F32 => (1, 4),
        GGML_TYPE_F16 => (1, 2),
        GGML_TYPE_Q8_0 => (32, 34), // fp16 scale (2B) + 32 x int8 (32B)
        other => {
            return Err(Error::InvalidModel(format!(
                "unsupported ggml tensor type {other}"
            )));
        }
    };
    if !ne0.is_multiple_of(blck_size) {
        return Err(Error::InvalidModel(format!(
            "tensor inner dimension {ne0} not divisible by block size {blck_size}"
        )));
    }
    let row_bytes = (ne0 / blck_size)
        .checked_mul(type_size)
        .ok_or_else(|| Error::InvalidModel("tensor row byte size overflow".into()))?;
    row_bytes
        .checked_mul(rows)
        .ok_or_else(|| Error::InvalidModel("tensor total byte size overflow".into()))
}

fn align_up(value: u64, alignment: u64) -> Result<u64, Error> {
    if alignment == 0 || !alignment.is_power_of_two() {
        return Err(Error::InvalidModel(format!(
            "invalid GGUF alignment {alignment}"
        )));
    }
    let rem = value % alignment;
    if rem == 0 {
        Ok(value)
    } else {
        value
            .checked_add(alignment - rem)
            .ok_or_else(|| Error::InvalidModel("alignment overflow".into()))
    }
}

struct ExpectedTensor {
    name: String,
    dims: &'static [u64],
    allowed_types: &'static [u32],
}

fn expected_sensevoice_tensors() -> Vec<ExpectedTensor> {
    const D_IN: u64 = EXPECTED_INPUT_SIZE as u64; // 560
    const D_MODEL: u64 = EXPECTED_OUTPUT_SIZE as u64; // 512
    const D_3MODEL: u64 = 3 * D_MODEL; // 1536
    const D_4MODEL: u64 = 4 * D_MODEL; // 2048
    const K: u64 = EXPECTED_KERNEL_SIZE as u64; // 11
    const V: u64 = EXPECTED_VOCAB_SIZE as u64; // 25055

    let mut table = Vec::with_capacity(919);
    let mut push = |name: String, dims: &'static [u64], allowed_types: &'static [u32]| {
        table.push(ExpectedTensor {
            name,
            dims,
            allowed_types,
        });
    };

    push("cmvn.shift".into(), &[1], ALLOWED_F32_ONLY);
    push("cmvn.scale".into(), &[D_IN], ALLOWED_F32_ONLY);
    push("encoder.after_norm.weight".into(), &[D_MODEL], ALLOWED_F32_ONLY);
    push("encoder.after_norm.bias".into(), &[D_MODEL], ALLOWED_F32_ONLY);
    push("encoder.tp_norm.weight".into(), &[D_MODEL], ALLOWED_F32_ONLY);
    push("encoder.tp_norm.bias".into(), &[D_MODEL], ALLOWED_F32_ONLY);
    push("ctc.ctc_lo.weight".into(), &[D_MODEL, V], ALLOWED_MATRIX_Q8_F16_F32);
    push("ctc.ctc_lo.bias".into(), &[V], ALLOWED_F32_ONLY);
    push("embed.weight".into(), &[D_IN, EXPECTED_EMBED_ROWS], ALLOWED_F32_ONLY);

    let mut add_block = |prefix: &str, first_block: bool| {
        let (in_dims, qkv_dims, qkv_types): (&'static [u64], &'static [u64], &'static [u32]) =
            if first_block {
                (&[D_IN], &[D_IN, D_3MODEL], ALLOWED_MATRIX_F16_F32)
            } else {
                (&[D_MODEL], &[D_MODEL, D_3MODEL], ALLOWED_MATRIX_Q8_F16_F32)
            };
        push(format!("{prefix}.norm1.weight"), in_dims, ALLOWED_F32_ONLY);
        push(format!("{prefix}.norm1.bias"), in_dims, ALLOWED_F32_ONLY);
        push(format!("{prefix}.self_attn.linear_q_k_v.weight"), qkv_dims, qkv_types);
        push(format!("{prefix}.self_attn.linear_q_k_v.bias"), &[D_3MODEL], ALLOWED_F32_ONLY);
        push(format!("{prefix}.self_attn.fsmn_block.weight"), &[D_MODEL, K], ALLOWED_F32_ONLY);
        push(
            format!("{prefix}.self_attn.linear_out.weight"),
            &[D_MODEL, D_MODEL],
            ALLOWED_MATRIX_Q8_F16_F32,
        );
        push(format!("{prefix}.self_attn.linear_out.bias"), &[D_MODEL], ALLOWED_F32_ONLY);
        push(format!("{prefix}.norm2.weight"), &[D_MODEL], ALLOWED_F32_ONLY);
        push(format!("{prefix}.norm2.bias"), &[D_MODEL], ALLOWED_F32_ONLY);
        push(
            format!("{prefix}.feed_forward.w_1.weight"),
            &[D_MODEL, D_4MODEL],
            ALLOWED_MATRIX_Q8_F16_F32,
        );
        push(format!("{prefix}.feed_forward.w_1.bias"), &[D_4MODEL], ALLOWED_F32_ONLY);
        push(
            format!("{prefix}.feed_forward.w_2.weight"),
            &[D_4MODEL, D_MODEL],
            ALLOWED_MATRIX_Q8_F16_F32,
        );
        push(format!("{prefix}.feed_forward.w_2.bias"), &[D_MODEL], ALLOWED_F32_ONLY);
    };

    add_block("encoder.encoders0.0", true);
    for i in 0..(EXPECTED_NUM_BLOCKS - 1) {
        add_block(&format!("encoder.encoders.{i}"), false);
    }
    for i in 0..EXPECTED_TP_BLOCKS {
        add_block(&format!("encoder.tp_encoders.{i}"), false);
    }
    table
}

/// Validates a SenseVoice GGUF model (header only) or a TinyASR `tinyasr-config-1` JSON config.
pub fn check_model(path: impl AsRef<Path>) -> Result<ModelInfo, Error> {
    let path = path.as_ref();
    let mut file = File::open(path)?;
    let mut head = [0u8; 64];
    let n = file.read(&mut head)?;
    if n >= 4 && &head[..4] == GGUF_MAGIC {
        let parsed = parse_model_header_from_file(&file, false)?;
        return Ok(parsed.info);
    }
    if head[..n]
        .iter()
        .find(|b| !b.is_ascii_whitespace())
        .is_some_and(|&b| b == b'{')
    {
        return crate::tinyasr_backend::check_tinyasr_config(path);
    }
    let parsed = parse_model_header_from_file(&file, false)?;
    Ok(parsed.info)
}

#[cfg(test)]
pub(crate) fn parse_model_header(path: &Path, need_vocab: bool) -> Result<ParsedModelHeader, Error> {
    let file = File::open(path)?;
    parse_model_header_from_file(&file, need_vocab)
}

pub(crate) fn parse_model_header_from_file(
    file: &File,
    need_vocab: bool,
) -> Result<ParsedModelHeader, Error> {
    let file_size = file.metadata()?.len();
    if file_size < 24 {
        return Err(Error::InvalidModel("file is empty or too small to be GGUF".into()));
    }
    let mut r = BufReader::new(file);
    r.seek(SeekFrom::Start(0))?;

    let mut magic = [0u8; 4];
    r.read_exact(&mut magic).map_err(eof_as_invalid)?;
    if &magic != GGUF_MAGIC {
        return Err(Error::InvalidModel("not a GGUF file (bad magic)".into()));
    }

    let version = read_u32(&mut r)?;
    if version != 3 {
        return Err(Error::InvalidModel(format!(
            "unsupported GGUF version {version} (expected 3)"
        )));
    }
    let n_tensors = read_u64(&mut r)?;
    let n_kv = read_u64(&mut r)?;
    if n_tensors == 0 || n_tensors > MAX_TENSOR_COUNT {
        return Err(Error::InvalidModel(format!(
            "invalid tensor count {n_tensors}"
        )));
    }
    if n_kv > MAX_KV_COUNT {
        return Err(Error::InvalidModel(format!("invalid metadata count {n_kv}")));
    }

    let mut architecture: Option<String> = None;
    let mut explicit_structure: Option<String> = None;
    let mut alignment: u64 = GGUF_DEFAULT_ALIGNMENT;
    let mut input_size: Option<u32> = None;
    let mut output_size: Option<u32> = None;
    let mut attention_heads: Option<u32> = None;
    let mut num_blocks: Option<u32> = None;
    let mut tp_blocks: Option<u32> = None;
    let mut kernel_size: Option<u32> = None;
    let mut vocab_size: Option<u32> = None;
    let mut blank_id: Option<u32> = None;
    let mut query_tokens: Option<Vec<i32>> = None;
    let mut vocab: Vec<String> = Vec::new();
    let mut vocab_len: Option<u32> = None;
    let mut seen_kv_keys = HashSet::with_capacity(n_kv as usize);

    for _ in 0..n_kv {
        let key = read_string(&mut r, file_size)?;
        if !seen_kv_keys.insert(key.clone()) {
            return Err(Error::InvalidModel(format!("duplicate metadata key {key}")));
        }
        let vtype = read_u32(&mut r)?;
        match read_kv_value(&mut r, &key, vtype, file_size, need_vocab)? {
            KvValue::Str(s) if key == "general.architecture" => architecture = Some(s),
            KvValue::Str(s) if key == "keytao.structure_id" => explicit_structure = Some(s),
            KvValue::U32(v) if key == "general.alignment" => alignment = u64::from(v),
            KvValue::U32(v) if key == "sv.input_size" => input_size = Some(v),
            KvValue::U32(v) if key == "sv.output_size" => output_size = Some(v),
            KvValue::U32(v) if key == "sv.attention_heads" => attention_heads = Some(v),
            KvValue::U32(v) if key == "sv.num_blocks" => num_blocks = Some(v),
            KvValue::U32(v) if key == "sv.tp_blocks" => tp_blocks = Some(v),
            KvValue::U32(v) if key == "sv.kernel_size" => kernel_size = Some(v),
            KvValue::U32(v) if key == "sv.vocab_size" => vocab_size = Some(v),
            KvValue::U32(v) if key == "sv.blank_id" => blank_id = Some(v),
            KvValue::I32Array(v) if key == "sv.query_tokens" => query_tokens = Some(v),
            KvValue::StrArray(v) if key == "sv.vocab" => {
                vocab_len = Some(v.len() as u32);
                vocab = v;
            }
            KvValue::U32(len) if key == "sv.vocab" => vocab_len = Some(len),
            _ => {}
        }
    }

    if let Some(ref sid) = explicit_structure
        && sid != STRUCTURE_ID
    {
        return Err(Error::UnsupportedStructure(sid.clone()));
    }

    let architecture = architecture
        .ok_or_else(|| Error::InvalidModel("missing general.architecture metadata".into()))?;
    if architecture != EXPECTED_ARCHITECTURE {
        return Err(Error::UnsupportedStructure(architecture));
    }

    if alignment == 0 || !alignment.is_power_of_two() {
        return Err(Error::InvalidModel(format!(
            "invalid GGUF alignment {alignment}"
        )));
    }

    let input_size = input_size.ok_or_else(|| Error::InvalidModel("missing sv.input_size".into()))?;
    let output_size =
        output_size.ok_or_else(|| Error::InvalidModel("missing sv.output_size".into()))?;
    let attention_heads =
        attention_heads.ok_or_else(|| Error::InvalidModel("missing sv.attention_heads".into()))?;
    let num_blocks = num_blocks.ok_or_else(|| Error::InvalidModel("missing sv.num_blocks".into()))?;
    let tp_blocks = tp_blocks.ok_or_else(|| Error::InvalidModel("missing sv.tp_blocks".into()))?;
    let kernel_size =
        kernel_size.ok_or_else(|| Error::InvalidModel("missing sv.kernel_size".into()))?;
    let vocab_size = vocab_size.ok_or_else(|| Error::InvalidModel("missing sv.vocab_size".into()))?;
    let blank_id = blank_id.ok_or_else(|| Error::InvalidModel("missing sv.blank_id".into()))?;
    let query_tokens =
        query_tokens.ok_or_else(|| Error::InvalidModel("missing sv.query_tokens".into()))?;
    let vocab_len = vocab_len.ok_or_else(|| Error::InvalidModel("missing sv.vocab".into()))?;

    // Pin every sensevoice-small-1 structure parameter to the exact values of the real file.
    if input_size != EXPECTED_INPUT_SIZE
        || output_size != EXPECTED_OUTPUT_SIZE
        || attention_heads != EXPECTED_ATTENTION_HEADS
        || num_blocks != EXPECTED_NUM_BLOCKS
        || tp_blocks != EXPECTED_TP_BLOCKS
        || kernel_size != EXPECTED_KERNEL_SIZE
        || vocab_size != EXPECTED_VOCAB_SIZE
        || blank_id != EXPECTED_BLANK_ID
        || vocab_len != EXPECTED_VOCAB_SIZE
        || query_tokens.len() != EXPECTED_QUERY_TOKENS_LEN
    {
        return Err(Error::UnsupportedStructure(format!(
            "sensevoice-small parameters do not match {STRUCTURE_ID} (lfr={EXPECTED_LFR_M}/{EXPECTED_LFR_N}, mel={EXPECTED_NMEL}, in={input_size}, out={output_size}, heads={attention_heads}, blocks={num_blocks}+{tp_blocks}, k={kernel_size}, vocab={vocab_size}, blank={blank_id})"
        )));
    }
    for &qid in &query_tokens {
        if qid < 0 || (qid as u64) >= EXPECTED_EMBED_ROWS {
            return Err(Error::InvalidModel(format!(
                "query token id {qid} out of range for embed.weight rows {EXPECTED_EMBED_ROWS}"
            )));
        }
    }

    let expected_table = expected_sensevoice_tensors();
    if n_tensors != expected_table.len() as u64 {
        return Err(Error::InvalidModel(format!(
            "unexpected tensor count {n_tensors} (expected {})",
            expected_table.len()
        )));
    }

    struct RawTensor {
        name: String,
        ggml_type: u32,
        dims: Vec<u64>,
        rel_offset: u64,
        nbytes: u64,
    }

    let mut raw_tensors = Vec::with_capacity(n_tensors as usize);
    let mut seen_names = HashSet::with_capacity(n_tensors as usize);
    for _ in 0..n_tensors {
        let name = read_string(&mut r, file_size)?;
        if !seen_names.insert(name.clone()) {
            return Err(Error::InvalidModel(format!("duplicate tensor name {name}")));
        }
        let ndims = read_u32(&mut r)?;
        if ndims == 0 || ndims > 4 {
            return Err(Error::InvalidModel(format!(
                "invalid ndims {ndims} for tensor {name}"
            )));
        }
        let mut dims = Vec::with_capacity(ndims as usize);
        for _ in 0..ndims {
            dims.push(read_u64(&mut r)?);
        }
        let ggml_type = read_u32(&mut r)?;
        let rel_offset = read_u64(&mut r)?;
        let nbytes = tensor_nbytes(ggml_type, &dims)?;
        raw_tensors.push(RawTensor {
            name,
            ggml_type,
            dims,
            rel_offset,
            nbytes,
        });
    }

    let header_end = r.stream_position()?;
    let data_offset = align_up(header_end, alignment)?;
    if data_offset > file_size {
        return Err(Error::InvalidModel(
            "GGUF tensor data offset exceeds file size".into(),
        ));
    }

    let mut tensors = Vec::with_capacity(raw_tensors.len());
    let mut ranges: Vec<(u64, u64)> = Vec::with_capacity(raw_tensors.len());
    for rt in raw_tensors {
        if rt.rel_offset % alignment != 0 {
            return Err(Error::InvalidModel(format!(
                "tensor {} offset {} is not aligned to {}",
                rt.name, rt.rel_offset, alignment
            )));
        }
        let abs_offset = data_offset
            .checked_add(rt.rel_offset)
            .ok_or_else(|| Error::InvalidModel("tensor offset overflow".into()))?;
        let end = abs_offset
            .checked_add(rt.nbytes)
            .ok_or_else(|| Error::InvalidModel("tensor end offset overflow".into()))?;
        if end > file_size {
            return Err(Error::InvalidModel(format!(
                "truncated model file: tensor {} ends at {} > file size {}",
                rt.name, end, file_size
            )));
        }
        ranges.push((abs_offset, end));
        tensors.push(ParsedTensor {
            name: rt.name,
            ggml_type: rt.ggml_type,
            dims: rt.dims,
            abs_offset,
        });
    }

    // Verify tensor byte ranges do not overlap.
    ranges.sort_unstable_by_key(|&(start, end)| (start, end));
    for w in ranges.windows(2) {
        if w[0].1 > w[1].0 {
            return Err(Error::InvalidModel(format!(
                "overlapping tensor ranges: [{}..{}) and [{}..{})",
                w[0].0, w[0].1, w[1].0, w[1].1
            )));
        }
    }

    // Validate every tensor against the exact sensevoice-small-1 table (name, shape, allowed types).
    let by_name: HashMap<&str, &ParsedTensor> =
        tensors.iter().map(|t| (t.name.as_str(), t)).collect();
    for spec in &expected_table {
        let t = by_name
            .get(spec.name.as_str())
            .ok_or_else(|| Error::InvalidModel(format!("missing tensor {}", spec.name)))?;
        if t.dims.as_slice() != spec.dims {
            return Err(Error::InvalidModel(format!(
                "unexpected shape for {}: {:?}, expected {:?}",
                spec.name, t.dims, spec.dims
            )));
        }
        if !spec.allowed_types.contains(&t.ggml_type) {
            return Err(Error::InvalidModel(format!(
                "unsupported ggml_type {} for {} (allowed: {:?})",
                t.ggml_type, spec.name, spec.allowed_types
            )));
        }
    }
    // Because tensors.len() == expected_table.len() and all names are unique, every
    // tensor in the file matched one entry in expected_table (no unexpected tensors).

    // Consume unused helper to keep warning-free without dead_code suppression.
    let _ = read_u8::<&[u8]>;

    Ok(ParsedModelHeader {
        info: ModelInfo {
            structure_id: STRUCTURE_ID.to_string(),
            architecture,
            input_size,
            output_size,
            attention_heads,
            num_blocks,
            tp_blocks,
            kernel_size,
            vocab_size,
            blank_id,
            tensor_count: tensors.len(),
            file_size,
        },
        query_tokens,
        vocab,
        tensors,
    })
}

#[cfg(any(test, feature = "test-utils"))]
mod synthetic {
    use super::*;
    use std::io::Write;

    pub(super) struct SyntheticSpec {
        pub(super) architecture: String,
        pub(super) input_size: u32,
        pub(super) output_size: u32,
        pub(super) attention_heads: u32,
        pub(super) num_blocks: u32,
        pub(super) tp_blocks: u32,
        pub(super) kernel_size: u32,
        pub(super) vocab_size: u32,
        pub(super) blank_id: u32,
        pub(super) query_tokens: Vec<i32>,
        pub(super) bad_vocab_bytes: Option<(usize, Vec<u8>)>,
        pub(super) extra_sv_kv: Option<(String, u32)>,
        pub(super) alignment: Option<u32>,
        pub(super) embed_rows: u64,
        pub(super) type_overrides: Vec<(String, u32)>,
        pub(super) rename_tensor: Option<(String, String)>,
        pub(super) extra_tensor: Option<(String, Vec<u64>, u32)>,
        pub(super) overlap_all_zero: bool,
        pub(super) partial_overlap: bool,
        pub(super) unaligned_first: bool,
        pub(super) truncate_by: u64,
    }

    impl Default for SyntheticSpec {
        fn default() -> Self {
            Self {
                architecture: "sensevoice-small".into(),
                input_size: 560,
                output_size: 512,
                attention_heads: 4,
                num_blocks: 50,
                tp_blocks: 20,
                kernel_size: 11,
                vocab_size: 25055,
                blank_id: 0,
                query_tokens: vec![0, 1, 2, 14],
                bad_vocab_bytes: None,
                extra_sv_kv: None,
                alignment: None,
                embed_rows: 16,
                type_overrides: Vec::new(),
                rename_tensor: None,
                extra_tensor: None,
                overlap_all_zero: false,
                partial_overlap: false,
                unaligned_first: false,
                truncate_by: 0,
            }
        }
    }

    fn write_gguf_str(buf: &mut Vec<u8>, bytes: &[u8]) {
        buf.extend_from_slice(&(bytes.len() as u64).to_le_bytes());
        buf.extend_from_slice(bytes);
    }

    pub(super) fn write_synthetic_gguf(spec: &SyntheticSpec, file: &mut File) -> std::io::Result<()> {
        let mut tensors: Vec<(String, Vec<u64>, u32)> = vec![
            ("cmvn.shift".into(), vec![1], GGML_TYPE_F32),
            ("cmvn.scale".into(), vec![u64::from(spec.input_size)], GGML_TYPE_F32),
            ("encoder.after_norm.weight".into(), vec![u64::from(spec.output_size)], GGML_TYPE_F32),
            ("encoder.after_norm.bias".into(), vec![u64::from(spec.output_size)], GGML_TYPE_F32),
            ("encoder.tp_norm.weight".into(), vec![u64::from(spec.output_size)], GGML_TYPE_F32),
            ("encoder.tp_norm.bias".into(), vec![u64::from(spec.output_size)], GGML_TYPE_F32),
            (
                "ctc.ctc_lo.weight".into(),
                vec![u64::from(spec.output_size), u64::from(spec.vocab_size)],
                GGML_TYPE_Q8_0,
            ),
            ("ctc.ctc_lo.bias".into(), vec![u64::from(spec.vocab_size)], GGML_TYPE_F32),
            (
                "embed.weight".into(),
                vec![u64::from(spec.input_size), spec.embed_rows],
                GGML_TYPE_F32,
            ),
        ];

        let mut add_block = |prefix: &str, in_dim: u64, qkv_type: u32| {
            let d = u64::from(spec.output_size);
            let k = u64::from(spec.kernel_size);
            tensors.push((format!("{prefix}.self_attn.linear_out.weight"), vec![d, d], GGML_TYPE_Q8_0));
            tensors.push((format!("{prefix}.self_attn.linear_out.bias"), vec![d], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.self_attn.linear_q_k_v.weight"), vec![in_dim, 3 * d], qkv_type));
            tensors.push((format!("{prefix}.self_attn.linear_q_k_v.bias"), vec![3 * d], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.self_attn.fsmn_block.weight"), vec![d, k], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.feed_forward.w_1.weight"), vec![d, 4 * d], GGML_TYPE_Q8_0));
            tensors.push((format!("{prefix}.feed_forward.w_1.bias"), vec![4 * d], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.feed_forward.w_2.weight"), vec![4 * d, d], GGML_TYPE_Q8_0));
            tensors.push((format!("{prefix}.feed_forward.w_2.bias"), vec![d], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.norm1.weight"), vec![in_dim], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.norm1.bias"), vec![in_dim], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.norm2.weight"), vec![d], GGML_TYPE_F32));
            tensors.push((format!("{prefix}.norm2.bias"), vec![d], GGML_TYPE_F32));
        };

        add_block("encoder.encoders0.0", u64::from(spec.input_size), GGML_TYPE_F32);
        for i in 0..spec.num_blocks.saturating_sub(1) {
            add_block(&format!("encoder.encoders.{i}"), u64::from(spec.output_size), GGML_TYPE_Q8_0);
        }
        for i in 0..spec.tp_blocks {
            add_block(&format!("encoder.tp_encoders.{i}"), u64::from(spec.output_size), GGML_TYPE_Q8_0);
        }

        for (target, new_type) in &spec.type_overrides {
            for t in &mut tensors {
                if &t.0 == target {
                    t.2 = *new_type;
                }
            }
        }
        if let Some((ref old, ref new_name)) = spec.rename_tensor {
            for t in &mut tensors {
                if &t.0 == old {
                    t.0 = new_name.clone();
                }
            }
        }
        if let Some(ref extra) = spec.extra_tensor {
            tensors.push(extra.clone());
        }

        let mut kv_count = 11u64;
        if spec.extra_sv_kv.is_some() {
            kv_count += 1;
        }
        if spec.alignment.is_some() {
            kv_count += 1;
        }

        let mut buf = Vec::with_capacity(256 * 1024);
        buf.extend_from_slice(b"GGUF");
        buf.extend_from_slice(&3u32.to_le_bytes());
        buf.extend_from_slice(&(tensors.len() as u64).to_le_bytes());
        buf.extend_from_slice(&kv_count.to_le_bytes());

        // general.architecture
        write_gguf_str(&mut buf, b"general.architecture");
        buf.extend_from_slice(&8u32.to_le_bytes());
        write_gguf_str(&mut buf, spec.architecture.as_bytes());

        if let Some(al) = spec.alignment {
            write_gguf_str(&mut buf, b"general.alignment");
            buf.extend_from_slice(&4u32.to_le_bytes());
            buf.extend_from_slice(&al.to_le_bytes());
        }

        for (k, v) in [
            ("sv.input_size", spec.input_size),
            ("sv.output_size", spec.output_size),
            ("sv.attention_heads", spec.attention_heads),
            ("sv.num_blocks", spec.num_blocks),
            ("sv.tp_blocks", spec.tp_blocks),
            ("sv.kernel_size", spec.kernel_size),
            ("sv.vocab_size", spec.vocab_size),
            ("sv.blank_id", spec.blank_id),
        ] {
            write_gguf_str(&mut buf, k.as_bytes());
            buf.extend_from_slice(&4u32.to_le_bytes());
            buf.extend_from_slice(&v.to_le_bytes());
        }
        if let Some((ref k, v)) = spec.extra_sv_kv {
            write_gguf_str(&mut buf, k.as_bytes());
            buf.extend_from_slice(&4u32.to_le_bytes());
            buf.extend_from_slice(&v.to_le_bytes());
        }

        // sv.query_tokens
        write_gguf_str(&mut buf, b"sv.query_tokens");
        buf.extend_from_slice(&9u32.to_le_bytes());
        buf.extend_from_slice(&5u32.to_le_bytes());
        buf.extend_from_slice(&(spec.query_tokens.len() as u64).to_le_bytes());
        for &q in &spec.query_tokens {
            buf.extend_from_slice(&q.to_le_bytes());
        }

        // sv.vocab
        write_gguf_str(&mut buf, b"sv.vocab");
        buf.extend_from_slice(&9u32.to_le_bytes());
        buf.extend_from_slice(&8u32.to_le_bytes());
        buf.extend_from_slice(&(spec.vocab_size as u64).to_le_bytes());
        for i in 0..(spec.vocab_size as usize) {
            if let Some((idx, ref bytes)) = spec.bad_vocab_bytes
                && i == idx
            {
                write_gguf_str(&mut buf, bytes);
            } else {
                write_gguf_str(&mut buf, b"a");
            }
        }

        let align = u64::from(spec.alignment.unwrap_or(32)).max(1);
        let mut next_off = 0u64;
        let mut max_end = 0u64;
        for (idx, (name, dims, gtype)) in tensors.iter().enumerate() {
            write_gguf_str(&mut buf, name.as_bytes());
            buf.extend_from_slice(&(dims.len() as u32).to_le_bytes());
            for &d in dims {
                buf.extend_from_slice(&d.to_le_bytes());
            }
            buf.extend_from_slice(&gtype.to_le_bytes());
            let nb = tensor_nbytes(*gtype, dims).unwrap_or(4);
            let rel_off = if spec.overlap_all_zero {
                0
            } else if spec.partial_overlap && idx == 2 {
                // cmvn.scale starts at 32 with size 2240 (ends at 2272); put idx 2 at 64 (aligned, overlapping!).
                64
            } else if spec.unaligned_first && idx == 1 {
                16
            } else {
                next_off
            };
            buf.extend_from_slice(&rel_off.to_le_bytes());
            let end = rel_off.saturating_add(nb);
            max_end = max_end.max(end);
            let rem = end % align;
            next_off = if rem == 0 { end } else { end + (align - rem) };
        }

        let header_end = buf.len() as u64;
        let data_off = {
            let rem = header_end % align;
            if rem == 0 { header_end } else { header_end + (align - rem) }
        };
        let total_size = data_off.saturating_add(max_end).saturating_sub(spec.truncate_by);

        file.write_all(&buf)?;
        file.set_len(total_size)?;
        Ok(())
    }
}

/// Writes a sparse synthetic GGUF file that passes [`check_model`] without storing real weights.
/// Exposed only behind `feature = "test-utils"` for cross-crate integration tests.
#[cfg(feature = "test-utils")]
#[doc(hidden)]
pub fn write_sparse_valid_model(path: impl AsRef<Path>) -> std::io::Result<()> {
    let mut file = File::create(path)?;
    synthetic::write_synthetic_gguf(&synthetic::SyntheticSpec::default(), &mut file)
}

#[cfg(test)]
mod tests {
    use super::synthetic::{SyntheticSpec, write_synthetic_gguf};
    use super::*;
    use tempfile::NamedTempFile;

    fn build_synthetic_gguf(spec: &SyntheticSpec) -> NamedTempFile {
        let mut file = NamedTempFile::new().unwrap();
        write_synthetic_gguf(spec, file.as_file_mut()).unwrap();
        file
    }

    #[test]
    fn header_mutation_table_matches_exact_sensevoice_small_1() {
        // Baseline valid synthetic file must pass both check_model and full parse.
        let valid = build_synthetic_gguf(&SyntheticSpec::default());
        let info = check_model(valid.path()).expect("baseline synthetic model must pass");
        assert_eq!(info.structure_id, STRUCTURE_ID);
        assert_eq!(info.tensor_count, 919);

        // Allowed matrix weight types (Q8_0, F16, F32; encoders0.0 qkv F16/F32).
        let allowed_matrix_variants = SyntheticSpec {
            type_overrides: vec![
                ("encoder.encoders0.0.self_attn.linear_q_k_v.weight".into(), GGML_TYPE_F16),
                ("encoder.encoders0.0.self_attn.linear_out.weight".into(), GGML_TYPE_F16),
                ("encoder.encoders.0.feed_forward.w_1.weight".into(), GGML_TYPE_F32),
                ("ctc.ctc_lo.weight".into(), GGML_TYPE_F16),
            ],
            ..Default::default()
        };
        let f_ok = build_synthetic_gguf(&allowed_matrix_variants);
        assert!(check_model(f_ok.path()).is_ok(), "allowed matrix weight types must pass");

        // Reviewer mutations that MUST ALL be rejected by check_model AND parse_model_header(need_vocab=true).
        let bad_cases: Vec<(&str, SyntheticSpec)> = vec![
            (
                "norm1.weight F16",
                SyntheticSpec {
                    type_overrides: vec![("encoder.encoders0.0.norm1.weight".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "encoders.0 norm1.weight Q8_0",
                SyntheticSpec {
                    type_overrides: vec![("encoder.encoders.0.norm1.weight".into(), GGML_TYPE_Q8_0)],
                    ..Default::default()
                },
            ),
            (
                "norm1.bias F16",
                SyntheticSpec {
                    type_overrides: vec![("encoder.encoders0.0.norm1.bias".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "fsmn_block.weight F16",
                SyntheticSpec {
                    type_overrides: vec![("encoder.encoders0.0.self_attn.fsmn_block.weight".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "ctc.ctc_lo.bias F16",
                SyntheticSpec {
                    type_overrides: vec![("ctc.ctc_lo.bias".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "embed.weight F16",
                SyntheticSpec {
                    type_overrides: vec![("embed.weight".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "cmvn.scale F16",
                SyntheticSpec {
                    type_overrides: vec![("cmvn.scale".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "after_norm.weight F16",
                SyntheticSpec {
                    type_overrides: vec![("encoder.after_norm.weight".into(), GGML_TYPE_F16)],
                    ..Default::default()
                },
            ),
            (
                "encoders0.0 qkv Q8_0",
                SyntheticSpec {
                    type_overrides: vec![("encoder.encoders0.0.self_attn.linear_q_k_v.weight".into(), GGML_TYPE_Q8_0)],
                    ..Default::default()
                },
            ),
            (
                "kernel_size=501",
                SyntheticSpec {
                    kernel_size: 501,
                    ..Default::default()
                },
            ),
            (
                "embed.weight rows=50_000_000",
                SyntheticSpec {
                    embed_rows: 50_000_000,
                    ..Default::default()
                },
            ),
            (
                "output_size=256",
                SyntheticSpec {
                    output_size: 256,
                    ..Default::default()
                },
            ),
            (
                "num_blocks=49",
                SyntheticSpec {
                    num_blocks: 49,
                    ..Default::default()
                },
            ),
            (
                "tp_blocks=19",
                SyntheticSpec {
                    tp_blocks: 19,
                    ..Default::default()
                },
            ),
            (
                "attention_heads=8",
                SyntheticSpec {
                    attention_heads: 8,
                    ..Default::default()
                },
            ),
            (
                "vocab_size=25054",
                SyntheticSpec {
                    vocab_size: 25054,
                    ..Default::default()
                },
            ),
            (
                "blank_id=1",
                SyntheticSpec {
                    blank_id: 1,
                    ..Default::default()
                },
            ),
            (
                "query_tokens wrong len",
                SyntheticSpec {
                    query_tokens: vec![0, 1, 2],
                    ..Default::default()
                },
            ),
            (
                "query_tokens out of range",
                SyntheticSpec {
                    query_tokens: vec![0, 1, 2, 16],
                    ..Default::default()
                },
            ),
            (
                "all tensors overlapping at 0",
                SyntheticSpec {
                    overlap_all_zero: true,
                    ..Default::default()
                },
            ),
            (
                "partial tensor overlap",
                SyntheticSpec {
                    partial_overlap: true,
                    ..Default::default()
                },
            ),
            (
                "unaligned tensor offset",
                SyntheticSpec {
                    unaligned_first: true,
                    ..Default::default()
                },
            ),
            (
                "truncated 1 byte",
                SyntheticSpec {
                    truncate_by: 1,
                    ..Default::default()
                },
            ),
            (
                "invalid UTF-8 in sv.vocab[0]",
                SyntheticSpec {
                    bad_vocab_bytes: Some((0, vec![0xFF, 0xFE])),
                    ..Default::default()
                },
            ),
            (
                "NUL byte in sv.vocab[5]",
                SyntheticSpec {
                    bad_vocab_bytes: Some((5, b"ab\0c".to_vec())),
                    ..Default::default()
                },
            ),
            (
                "NUL byte in tensor name",
                SyntheticSpec {
                    rename_tensor: Some(("cmvn.shift".into(), "cmvn\0shift".into())),
                    ..Default::default()
                },
            ),
            (
                "unexpected extra tensor",
                SyntheticSpec {
                    extra_tensor: Some(("extra.weight".into(), vec![4], GGML_TYPE_F32)),
                    ..Default::default()
                },
            ),
            (
                "unexpected sv.* metadata key",
                SyntheticSpec {
                    extra_sv_kv: Some(("sv.unknown".into(), 1)),
                    ..Default::default()
                },
            ),
        ];

        for (label, spec) in &bad_cases {
            let f = build_synthetic_gguf(spec);
            assert!(
                check_model(f.path()).is_err(),
                "case '{label}' must be rejected by check_model"
            );
            assert!(
                parse_model_header(f.path(), true).is_err(),
                "case '{label}' must be rejected by parse_model_header(true)"
            );
        }
    }
}
