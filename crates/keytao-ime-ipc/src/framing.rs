use std::io::{self, Read, Write};

use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;

use crate::{Envelope, Request, RequestEnvelope, Response};

pub const MAX_FRAME_SIZE: usize = 1024 * 1024;

/// Read one u32 little-endian length-prefixed JSON frame.
/// Any framing error invalidates the connection; callers must reconnect.
pub fn read_frame<R: Read, T: DeserializeOwned>(reader: &mut R) -> io::Result<T> {
    let mut header = [0; 4];
    reader.read_exact(&mut header)?;
    let length = u32::from_le_bytes(header) as usize;
    if length > MAX_FRAME_SIZE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "IPC frame exceeds 1 MiB",
        ));
    }
    let mut payload = vec![0; length];
    reader.read_exact(&mut payload)?;
    // JSON errors can quote frame contents when their messages are logged.
    serde_json::from_slice(&payload).map_err(|error| {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "invalid IPC JSON at line {} column {}",
                error.line(),
                error.column()
            ),
        )
    })
}

/// Reject oversized payloads before writing any bytes to the connection.
pub fn write_frame<W: Write, T: Serialize>(writer: &mut W, message: &T) -> io::Result<()> {
    let payload = serde_json::to_vec(message)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    if payload.len() > MAX_FRAME_SIZE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "IPC frame exceeds 1 MiB",
        ));
    }
    writer.write_all(&(payload.len() as u32).to_le_bytes())?;
    writer.write_all(&payload)?;
    writer.flush()
}

/// Decode a request envelope, mapping unrecognized enum variants from newer
/// clients to `Request::Unknown` so the server can reply without dropping the
/// pipe connection.
pub fn read_request<R: Read>(reader: &mut R) -> io::Result<RequestEnvelope> {
    let raw: Envelope<Value> = read_frame(reader)?;
    let message = match serde_json::from_value(raw.message.clone()) {
        Ok(request) => request,
        Err(_) if matches!(raw.message, Value::String(_) | Value::Object(_)) => Request::Unknown,
        Err(_) => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid IPC request payload",
            ));
        }
    };
    Ok(RequestEnvelope {
        seq: raw.seq,
        message,
    })
}

/// A mismatched response is discarded. The caller must close and reconnect,
/// rather than consume later responses on an out-of-sync connection.
/// Unrecognized response variants from newer servers decode to
/// `Response::Unknown` so the client keeps the connection alive.
pub fn read_response<R: Read>(reader: &mut R, expected_seq: u64) -> io::Result<Response> {
    let raw: Envelope<Value> = read_frame(reader)?;
    if raw.seq != expected_seq {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "IPC response sequence mismatch: expected {expected_seq}, received {}",
                raw.seq
            ),
        ));
    }
    match serde_json::from_value(raw.message.clone()) {
        Ok(response) => Ok(response),
        Err(_) if matches!(raw.message, Value::String(_) | Value::Object(_)) => {
            Ok(Response::Unknown)
        }
        Err(_) => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid IPC response payload",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_errors_exclude_frame_contents() {
        let mut frame = Vec::new();
        write_frame(&mut frame, &"private input").unwrap();
        let error = read_frame::<_, u32>(&mut frame.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(!error.to_string().contains("private input"));
    }
}
