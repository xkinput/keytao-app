use std::fmt;
use std::io::{self, Read, Write};

use serde::{Deserialize, Serialize};

/// Maximum allowed payload size for any single protocol frame (1 MiB).
pub const MAX_FRAME_LEN: usize = 1024 * 1024;

pub const FRAME_START: u8 = 0x01;
pub const FRAME_AUDIO: u8 = 0x02;
pub const FRAME_FINISH: u8 = 0x03;
pub const FRAME_CANCEL: u8 = 0x04;

pub const FRAME_READY: u8 = 0x11;
pub const FRAME_UPDATE: u8 = 0x12;
pub const FRAME_CONVERTING: u8 = 0x13;
pub const FRAME_DONE: u8 = 0x14;
pub const FRAME_ERROR: u8 = 0x15;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    NoModel,
    NoMicrophone,
    NoPermission,
    Failed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClientMessage {
    Start { id: u64, model: String, mic: bool },
    Audio(Vec<i16>),
    Finish { id: u64 },
    Cancel { id: u64 },
}

#[derive(Debug, Clone, PartialEq)]
pub enum HelperMessage {
    Ready {
        id: u64,
    },
    Update {
        id: u64,
        fixed: String,
        open: String,
        level: f32,
        heard: bool,
    },
    Converting {
        id: u64,
        text: String,
    },
    Done {
        id: u64,
        text: String,
    },
    Error {
        id: u64,
        code: ErrorCode,
    },
}

impl HelperMessage {
    pub fn id(&self) -> u64 {
        match *self {
            Self::Ready { id }
            | Self::Update { id, .. }
            | Self::Converting { id, .. }
            | Self::Done { id, .. }
            | Self::Error { id, .. } => id,
        }
    }
}

#[derive(Debug)]
pub enum FrameError {
    Io(io::Error),
    UnexpectedEof,
    TooLarge(u32),
    InvalidType(u8),
    InvalidJson(serde_json::Error),
    InvalidAudioLength(usize),
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "frame I/O error: {e}"),
            Self::UnexpectedEof => write!(f, "unexpected EOF inside frame"),
            Self::TooLarge(len) => write!(f, "frame payload length {len} exceeds {MAX_FRAME_LEN}"),
            Self::InvalidType(t) => write!(f, "unknown frame type 0x{t:02x}"),
            Self::InvalidJson(e) => write!(f, "invalid JSON payload: {e}"),
            Self::InvalidAudioLength(n) => write!(f, "audio payload length {n} is not even"),
        }
    }
}

impl std::error::Error for FrameError {}

impl From<io::Error> for FrameError {
    fn from(err: io::Error) -> Self {
        Self::Io(err)
    }
}

impl From<serde_json::Error> for FrameError {
    fn from(err: serde_json::Error) -> Self {
        Self::InvalidJson(err)
    }
}

#[derive(Serialize, Deserialize)]
struct StartPayload {
    id: u64,
    model: String,
    mic: bool,
}

#[derive(Serialize, Deserialize)]
struct IdPayload {
    id: u64,
}

#[derive(Serialize, Deserialize)]
struct UpdatePayload {
    id: u64,
    fixed: String,
    open: String,
    level: f32,
    heard: bool,
}

#[derive(Serialize, Deserialize)]
struct TextPayload {
    id: u64,
    text: String,
}

#[derive(Serialize, Deserialize)]
struct ErrorPayload {
    id: u64,
    code: ErrorCode,
}

fn encode_raw_frame(frame_type: u8, payload: &[u8]) -> Result<Vec<u8>, FrameError> {
    if payload.len() > MAX_FRAME_LEN {
        return Err(FrameError::TooLarge(
            u32::try_from(payload.len()).unwrap_or(u32::MAX),
        ));
    }
    let len = payload.len() as u32;
    let mut buf = Vec::with_capacity(5 + payload.len());
    buf.push(frame_type);
    buf.extend_from_slice(&len.to_le_bytes());
    buf.extend_from_slice(payload);
    Ok(buf)
}

fn read_raw_frame<R: Read>(reader: &mut R) -> Result<Option<(u8, Vec<u8>)>, FrameError> {
    let mut type_byte = [0u8; 1];
    match reader.read(&mut type_byte) {
        Ok(0) => return Ok(None),
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::Interrupted => {
            return read_raw_frame(reader);
        }
        Err(e) => return Err(FrameError::Io(e)),
    }

    let mut len_bytes = [0u8; 4];
    read_exact_or_eof(reader, &mut len_bytes)?;
    let len = u32::from_le_bytes(len_bytes);
    if (len as usize) > MAX_FRAME_LEN {
        return Err(FrameError::TooLarge(len));
    }

    let mut payload = vec![0u8; len as usize];
    if !payload.is_empty() {
        read_exact_or_eof(reader, &mut payload)?;
    }
    Ok(Some((type_byte[0], payload)))
}

fn read_exact_or_eof<R: Read>(reader: &mut R, buf: &mut [u8]) -> Result<(), FrameError> {
    match reader.read_exact(buf) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => Err(FrameError::UnexpectedEof),
        Err(e) => Err(FrameError::Io(e)),
    }
}

pub fn encode_client_frame(msg: &ClientMessage) -> Result<Vec<u8>, FrameError> {
    match msg {
        ClientMessage::Start { id, model, mic } => {
            let payload = serde_json::to_vec(&StartPayload {
                id: *id,
                model: model.clone(),
                mic: *mic,
            })?;
            encode_raw_frame(FRAME_START, &payload)
        }
        ClientMessage::Audio(samples) => {
            let byte_len = samples.len().saturating_mul(2);
            if byte_len > MAX_FRAME_LEN {
                return Err(FrameError::TooLarge(
                    u32::try_from(byte_len).unwrap_or(u32::MAX),
                ));
            }
            let mut buf = Vec::with_capacity(5 + byte_len);
            buf.push(FRAME_AUDIO);
            buf.extend_from_slice(&(byte_len as u32).to_le_bytes());
            for &s in samples {
                buf.extend_from_slice(&s.to_le_bytes());
            }
            Ok(buf)
        }
        ClientMessage::Finish { id } => {
            let payload = serde_json::to_vec(&IdPayload { id: *id })?;
            encode_raw_frame(FRAME_FINISH, &payload)
        }
        ClientMessage::Cancel { id } => {
            let payload = serde_json::to_vec(&IdPayload { id: *id })?;
            encode_raw_frame(FRAME_CANCEL, &payload)
        }
    }
}

pub fn write_client_frame<W: Write>(writer: &mut W, msg: &ClientMessage) -> Result<(), FrameError> {
    let bytes = encode_client_frame(msg)?;
    writer.write_all(&bytes)?;
    writer.flush()?;
    Ok(())
}

pub fn read_client_frame<R: Read>(reader: &mut R) -> Result<Option<ClientMessage>, FrameError> {
    let Some((frame_type, payload)) = read_raw_frame(reader)? else {
        return Ok(None);
    };
    let msg = match frame_type {
        FRAME_START => {
            let p: StartPayload = serde_json::from_slice(&payload)?;
            ClientMessage::Start {
                id: p.id,
                model: p.model,
                mic: p.mic,
            }
        }
        FRAME_AUDIO => {
            if !payload.len().is_multiple_of(2) {
                return Err(FrameError::InvalidAudioLength(payload.len()));
            }
            let mut samples = Vec::with_capacity(payload.len() / 2);
            for &chunk in payload.as_chunks::<2>().0 {
                samples.push(i16::from_le_bytes(chunk));
            }
            ClientMessage::Audio(samples)
        }
        FRAME_FINISH => {
            let p: IdPayload = serde_json::from_slice(&payload)?;
            ClientMessage::Finish { id: p.id }
        }
        FRAME_CANCEL => {
            let p: IdPayload = serde_json::from_slice(&payload)?;
            ClientMessage::Cancel { id: p.id }
        }
        other => return Err(FrameError::InvalidType(other)),
    };
    Ok(Some(msg))
}

pub fn encode_helper_frame(msg: &HelperMessage) -> Result<Vec<u8>, FrameError> {
    match msg {
        HelperMessage::Ready { id } => {
            let payload = serde_json::to_vec(&IdPayload { id: *id })?;
            encode_raw_frame(FRAME_READY, &payload)
        }
        HelperMessage::Update {
            id,
            fixed,
            open,
            level,
            heard,
        } => {
            let payload = serde_json::to_vec(&UpdatePayload {
                id: *id,
                fixed: fixed.clone(),
                open: open.clone(),
                level: if level.is_finite() {
                    level.clamp(0.0, 1.0)
                } else {
                    0.0
                },
                heard: *heard,
            })?;
            encode_raw_frame(FRAME_UPDATE, &payload)
        }
        HelperMessage::Converting { id, text } => {
            let payload = serde_json::to_vec(&TextPayload {
                id: *id,
                text: text.clone(),
            })?;
            encode_raw_frame(FRAME_CONVERTING, &payload)
        }
        HelperMessage::Done { id, text } => {
            let payload = serde_json::to_vec(&TextPayload {
                id: *id,
                text: text.clone(),
            })?;
            encode_raw_frame(FRAME_DONE, &payload)
        }
        HelperMessage::Error { id, code } => {
            let payload = serde_json::to_vec(&ErrorPayload {
                id: *id,
                code: *code,
            })?;
            encode_raw_frame(FRAME_ERROR, &payload)
        }
    }
}

pub fn write_helper_frame<W: Write>(writer: &mut W, msg: &HelperMessage) -> Result<(), FrameError> {
    let bytes = encode_helper_frame(msg)?;
    writer.write_all(&bytes)?;
    writer.flush()?;
    Ok(())
}

pub fn read_helper_frame<R: Read>(reader: &mut R) -> Result<Option<HelperMessage>, FrameError> {
    let Some((frame_type, payload)) = read_raw_frame(reader)? else {
        return Ok(None);
    };
    let msg = match frame_type {
        FRAME_READY => {
            let p: IdPayload = serde_json::from_slice(&payload)?;
            HelperMessage::Ready { id: p.id }
        }
        FRAME_UPDATE => {
            let p: UpdatePayload = serde_json::from_slice(&payload)?;
            HelperMessage::Update {
                id: p.id,
                fixed: p.fixed,
                open: p.open,
                level: if p.level.is_finite() {
                    p.level.clamp(0.0, 1.0)
                } else {
                    0.0
                },
                heard: p.heard,
            }
        }
        FRAME_CONVERTING => {
            let p: TextPayload = serde_json::from_slice(&payload)?;
            HelperMessage::Converting {
                id: p.id,
                text: p.text,
            }
        }
        FRAME_DONE => {
            let p: TextPayload = serde_json::from_slice(&payload)?;
            HelperMessage::Done {
                id: p.id,
                text: p.text,
            }
        }
        FRAME_ERROR => {
            let p: ErrorPayload = serde_json::from_slice(&payload)?;
            HelperMessage::Error {
                id: p.id,
                code: p.code,
            }
        }
        other => return Err(FrameError::InvalidType(other)),
    };
    Ok(Some(msg))
}

/// Joins finalized (`fixed`) and in-progress (`open`) text segments without inserting stray
/// spaces between CJK characters while separating adjacent Latin words cleanly.
pub fn join_text(fixed: &str, open: &str) -> String {
    let a = fixed.trim();
    let b = open.trim();
    if a.is_empty() {
        return b.to_string();
    }
    if b.is_empty() {
        return a.to_string();
    }
    let last = a.chars().next_back().unwrap();
    let first = b.chars().next().unwrap();
    let needs_space = (last.is_ascii_alphanumeric() && first.is_ascii_alphanumeric())
        || (matches!(last, '.' | ',' | '?' | '!' | ':' | ';') && first.is_ascii_alphanumeric());
    if needs_space {
        format!("{a} {b}")
    } else {
        format!("{a}{b}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn roundtrip_client_and_helper_frames() {
        let client_msgs = vec![
            ClientMessage::Start {
                id: 1,
                model: "/path/to/model.gguf".into(),
                mic: true,
            },
            ClientMessage::Audio(vec![-32768, -1, 0, 1, 32767]),
            ClientMessage::Finish { id: 1 },
            ClientMessage::Cancel { id: 2 },
        ];
        let mut buf = Vec::new();
        for m in &client_msgs {
            write_client_frame(&mut buf, m).unwrap();
        }
        let mut cursor = Cursor::new(buf);
        for expected in &client_msgs {
            assert_eq!(read_client_frame(&mut cursor).unwrap().as_ref(), Some(expected));
        }
        assert_eq!(read_client_frame(&mut cursor).unwrap(), None);

        let helper_msgs = vec![
            HelperMessage::Ready { id: 3 },
            HelperMessage::Update {
                id: 3,
                fixed: "你好".into(),
                open: "世界".into(),
                level: 0.42,
                heard: true,
            },
            HelperMessage::Converting {
                id: 3,
                text: "你好世界".into(),
            },
            HelperMessage::Done {
                id: 3,
                text: "你好世界。".into(),
            },
            HelperMessage::Error {
                id: 4,
                code: ErrorCode::NoPermission,
            },
        ];
        let mut hbuf = Vec::new();
        for m in &helper_msgs {
            write_helper_frame(&mut hbuf, m).unwrap();
        }
        let mut hcursor = Cursor::new(hbuf);
        for expected in &helper_msgs {
            assert_eq!(read_helper_frame(&mut hcursor).unwrap().as_ref(), Some(expected));
        }
        assert_eq!(read_helper_frame(&mut hcursor).unwrap(), None);
    }

    #[test]
    fn rejects_oversized_invalid_type_and_odd_audio_frames() {
        let huge_hdr = [
            FRAME_READY,
            ((MAX_FRAME_LEN as u32 + 1) & 0xff) as u8,
            (((MAX_FRAME_LEN as u32 + 1) >> 8) & 0xff) as u8,
            (((MAX_FRAME_LEN as u32 + 1) >> 16) & 0xff) as u8,
            (((MAX_FRAME_LEN as u32 + 1) >> 24) & 0xff) as u8,
        ];
        assert!(matches!(
            read_helper_frame(&mut Cursor::new(huge_hdr)),
            Err(FrameError::TooLarge(_))
        ));

        let bad_type = [0x99, 2, 0, 0, 0, b'{', b'}'];
        assert!(matches!(
            read_helper_frame(&mut Cursor::new(bad_type)),
            Err(FrameError::InvalidType(0x99))
        ));

        let odd_audio = [FRAME_AUDIO, 3, 0, 0, 0, 1, 2, 3];
        assert!(matches!(
            read_client_frame(&mut Cursor::new(odd_audio)),
            Err(FrameError::InvalidAudioLength(3))
        ));
    }
}
