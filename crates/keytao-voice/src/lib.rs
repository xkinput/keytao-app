//! Desktop voice dictation protocol and non-blocking client for the `keytao-voice` helper process.

mod client;
mod process;
pub mod protocol;

pub use client::{Dictation, HelperSpec, Phase, View};
pub use protocol::{
    ClientMessage, ErrorCode, FrameError, HelperMessage, MAX_FRAME_LEN, encode_client_frame,
    encode_helper_frame, join_text, read_client_frame, read_helper_frame, write_client_frame,
    write_helper_frame,
};
