use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use crate::error::Error;

/// Structure identifier guaranteed by this engine.
pub const STRUCTURE_ID: &str = "sensevoice-small-1";

const GGUF_MAGIC: &[u8; 4] = b"GGUF";
const GGUF_DEFAULT_ALIGNMENT: u64 = 32;
const MAX_STRING_BYTES: u64 = 64 * 1024;
const MAX_KV_COUNT: u64 = 4096;
const MAX_TENSOR_COUNT: u64 = 4096;
const MAX_ARRAY_LEN: u64 = 200_000;
const EXPECTED_INPUT_SIZE: u32 = 560;

// ggml_type numeric values matching vendor/ggml/include/ggml.h
pub(crate) const GGML_TYPE_F32: u32 = 0;
pub(crate) const GGML_TYPE_F16: u32 = 1;
pub(crate) const GGML_TYPE_Q8_0: u32 = 8;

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

fn read_string<R: Read + Seek>(r: &mut R, file_size: u64) -> Result<String, Error> {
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
    let mut buf = vec![0u8; len as usize];
    r.read_exact(&mut buf).map_err(eof_as_invalid)?;
    String::from_utf8(buf).map_err(|_| Error::InvalidModel("non-UTF-8 string in GGUF header".into()))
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
            if elem_type != 5 || count == 0 || count > 16 {
                return Err(Error::InvalidModel(
                    "sv.query_tokens must be a non-empty i32 array (<= 16)".into(),
                ));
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
            if elem_type != 8 || count == 0 || count > MAX_ARRAY_LEN {
                return Err(Error::InvalidModel(
                    "sv.vocab must be a non-empty string array".into(),
                ));
            }
            if need_vocab {
                let mut vocab = Vec::with_capacity(count as usize);
                for _ in 0..count {
                    vocab.push(read_string(r, file_size)?);
                }
                Ok(KvValue::StrArray(vocab))
            } else {
                for _ in 0..count {
                    let len = read_u64(r)?;
                    if len > MAX_STRING_BYTES {
                        return Err(Error::InvalidModel("vocab token exceeds string limit".into()));
                    }
                    skip_bytes(r, len, file_size)?;
                }
                Ok(KvValue::U32(count as u32))
            }
        }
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

fn check_layer_tensors(
    by_name: &HashMap<&str, &ParsedTensor>,
    prefix: &str,
    in_dim: u64,
    d_model: u64,
    kernel_size: u64,
) -> Result<(), Error> {
    let check_2d = |suffix: &str, e0: u64, e1: u64| -> Result<(), Error> {
        let full = format!("{prefix}{suffix}");
        let t = by_name
            .get(full.as_str())
            .ok_or_else(|| Error::InvalidModel(format!("missing tensor {full}")))?;
        if t.dims.as_slice() != [e0, e1] {
            return Err(Error::InvalidModel(format!(
                "unexpected shape for {full}: {:?}, expected [{e0}, {e1}]",
                t.dims
            )));
        }
        Ok(())
    };
    let check_1d = |suffix: &str, e0: u64| -> Result<(), Error> {
        let full = format!("{prefix}{suffix}");
        let t = by_name
            .get(full.as_str())
            .ok_or_else(|| Error::InvalidModel(format!("missing tensor {full}")))?;
        if t.dims.as_slice() != [e0] {
            return Err(Error::InvalidModel(format!(
                "unexpected shape for {full}: {:?}, expected [{e0}]",
                t.dims
            )));
        }
        Ok(())
    };

    check_1d("norm1.weight", in_dim)?;
    check_1d("norm1.bias", in_dim)?;
    check_2d("self_attn.linear_q_k_v.weight", in_dim, 3 * d_model)?;
    check_1d("self_attn.linear_q_k_v.bias", 3 * d_model)?;
    check_2d("self_attn.fsmn_block.weight", d_model, kernel_size)?;
    check_2d("self_attn.linear_out.weight", d_model, d_model)?;
    check_1d("self_attn.linear_out.bias", d_model)?;
    check_1d("norm2.weight", d_model)?;
    check_1d("norm2.bias", d_model)?;
    check_2d("feed_forward.w_1.weight", d_model, 4 * d_model)?;
    check_1d("feed_forward.w_1.bias", 4 * d_model)?;
    check_2d("feed_forward.w_2.weight", 4 * d_model, d_model)?;
    check_1d("feed_forward.w_2.bias", d_model)?;
    Ok(())
}

/// Validates a SenseVoice GGUF model by reading only its header and checking tensor bounds.
pub fn check_model(path: impl AsRef<Path>) -> Result<ModelInfo, Error> {
    let parsed = parse_model_header(path.as_ref(), false)?;
    Ok(parsed.info)
}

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
    if architecture != "sensevoice-small" && architecture != STRUCTURE_ID {
        return Err(Error::UnsupportedStructure(architecture));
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

    if input_size != EXPECTED_INPUT_SIZE {
        return Err(Error::UnsupportedStructure(format!(
            "sv.input_size={input_size} (expected {EXPECTED_INPUT_SIZE})"
        )));
    }
    if output_size == 0
        || attention_heads == 0
        || output_size % attention_heads != 0
        || num_blocks == 0
        || num_blocks > 128
        || tp_blocks > 128
        || kernel_size == 0
        || kernel_size % 2 != 1
        || vocab_size == 0
        || blank_id >= vocab_size
        || vocab_len != vocab_size
    {
        return Err(Error::InvalidModel(
            "SenseVoice hyperparameters are inconsistent or out of range".into(),
        ));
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
    let mut max_aligned_end = data_offset;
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
        let aligned_end = align_up(end, alignment)?;
        if aligned_end > max_aligned_end {
            max_aligned_end = aligned_end;
        }
        tensors.push(ParsedTensor {
            name: rt.name,
            ggml_type: rt.ggml_type,
            dims: rt.dims,
            abs_offset,
        });
    }
    if max_aligned_end > file_size {
        return Err(Error::InvalidModel(format!(
            "truncated model file: aligned tensor data ends at {max_aligned_end} > file size {file_size}"
        )));
    }

    // Validate all required tensors and their shapes for sensevoice-small-1.
    let by_name: HashMap<&str, &ParsedTensor> =
        tensors.iter().map(|t| (t.name.as_str(), t)).collect();
    let d_model = u64::from(output_size);
    let in_dim = u64::from(input_size);
    let k = u64::from(kernel_size);
    let v = u64::from(vocab_size);

    check_layer_tensors(&by_name, "encoder.encoders0.0.", in_dim, d_model, k)?;
    for i in 0..(num_blocks - 1) {
        check_layer_tensors(
            &by_name,
            &format!("encoder.encoders.{i}."),
            d_model,
            d_model,
            k,
        )?;
    }
    for i in 0..tp_blocks {
        check_layer_tensors(
            &by_name,
            &format!("encoder.tp_encoders.{i}."),
            d_model,
            d_model,
            k,
        )?;
    }

    for &(name, expected) in &[
        ("encoder.after_norm.weight", [d_model].as_slice()),
        ("encoder.after_norm.bias", [d_model].as_slice()),
        ("encoder.tp_norm.weight", [d_model].as_slice()),
        ("encoder.tp_norm.bias", [d_model].as_slice()),
        ("ctc.ctc_lo.weight", [d_model, v].as_slice()),
        ("ctc.ctc_lo.bias", [v].as_slice()),
    ] {
        let t = by_name
            .get(name)
            .ok_or_else(|| Error::InvalidModel(format!("missing tensor {name}")))?;
        if t.dims.as_slice() != expected {
            return Err(Error::InvalidModel(format!(
                "unexpected shape for {name}: {:?}, expected {expected:?}",
                t.dims
            )));
        }
    }

    let embed = by_name
        .get("embed.weight")
        .ok_or_else(|| Error::InvalidModel("missing tensor embed.weight".into()))?;
    if embed.dims.len() != 2 || embed.dims[0] != in_dim || embed.dims[1] == 0 {
        return Err(Error::InvalidModel(format!(
            "unexpected shape for embed.weight: {:?}",
            embed.dims
        )));
    }
    if embed.ggml_type != GGML_TYPE_F32 && embed.ggml_type != GGML_TYPE_F16 {
        return Err(Error::InvalidModel(
            "embed.weight must be F32 or F16".into(),
        ));
    }
    for &qid in &query_tokens {
        if qid < 0 || (qid as u64) >= embed.dims[1] {
            return Err(Error::InvalidModel(format!(
                "query token id {qid} out of range for embed.weight rows {}",
                embed.dims[1]
            )));
        }
    }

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
