//! Platform-independent messages and framing for the IME engine server.

pub mod engine_config;
mod framing;
mod pipe_io;

pub use engine_config::{pipe_name, EngineMode};
pub use framing::{read_frame, read_request, read_response, write_frame, MAX_FRAME_SIZE};
pub use pipe_io::classify_read;
use keytao_core::{DeployProgress, ImeState, InputContextPolicy, KeyProcessResult};
use serde::{Deserialize, Serialize};

/// The server accepts this protocol version and its immediate predecessor.
pub const PROTOCOL_VERSION: u32 = 6;

/// Lowest wire protocol version whose server understands `Request::KeyLeftToApplication`.
pub const KEY_LEFT_TO_APPLICATION_PROTOCOL: u32 = 6;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum ClientRole {
    Ime,
    App,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub enum Request {
    /// These client claims do not replace server-side process/token checks.
    Hello {
        protocol: u32,
        client_build: String,
        role: ClientRole,
        is_appcontainer: bool,
    },
    /// Maps to `ImeEngineBackend::build`.
    CreateSession,
    /// One entry for `process_key`, or a press/release pair for Shift.
    /// The server processes entries in order and returns the last result.
    ProcessKeys {
        keys: Vec<(u32, u32)>,
    },
    ProcessEnter,
    SelectCandidate {
        index: usize,
    },
    ChangePage {
        backward: bool,
    },
    Reset,
    GetState,
    CandidateWordAction {
        index: usize,
    },
    SetInputPolicy {
        policy: InputContextPolicy,
    },
    SetEnglishMode {
        enabled: bool,
    },
    /// The client compares the generation to implement `reload_needed`.
    Generation,
    /// The App's deployment path; requires server authorization.
    Deploy,
    /// Uses the same authorization as Deploy and streams progress before Deployed.
    DeployPackages {
        plan: String,
    },
    /// A replacement server may ask the installed server to exit.
    Shutdown,
    SetContextAsciiMode {
        enabled: Option<bool>,
    },
    /// Notify the session that a key press was left to the application.
    KeyLeftToApplication {
        keysym: u32,
        mask: u32,
    },
    /// Tell the overlay that the user is actively interacting with the list.
    MarkPredictionInUse,
    /// Forget one habit suggestion for the current context and return updated state.
    ForgetHabitSuggestion {
        text: String,
    },
    VoiceToggle,
    VoiceCancel,
    VoicePoll {
        ack: u64,
    },
    /// Forward-compatibility placeholder for a request variant not known to this build.
    Unknown,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VoicePhase {
    Listening,
    Converting,
    NoPermission,
    NoMicrophone,
    NoModel,
    Failed,
    #[default]
    #[serde(other)]
    Hidden,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct VoiceView {
    #[serde(default)]
    pub epoch: u64,
    #[serde(default)]
    pub dictation: u64,
    #[serde(default)]
    pub phase: VoicePhase,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub level: f32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_id: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum EngineError {
    Busy,
    NotReady,
    Unsupported,
    Failed(String),
}

impl EngineError {
    fn into_optional<T>(self) -> Result<Option<T>, String> {
        match self {
            Self::Busy | Self::NotReady | Self::Unsupported => Ok(None),
            Self::Failed(message) => Err(message),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub enum Response {
    HelloOk {
        protocol: u32,
        server_build: String,
    },
    HelloErr(String),
    Handle {
        schema_id: String,
    },
    Ok,
    Key(Option<KeyProcessResult>),
    /// `GetState` returns `Some`; optional-state methods may return `None`.
    State(Option<ImeState>),
    CandidateWordAction(Option<keytao_core::lua_action::LuaActionRequest>),
    English(Result<ImeState, String>),
    Generation(u64),
    DeployProgress(DeployProgress),
    Deployed(Result<(), String>),
    Voice(VoiceView),
    Err(EngineError),
    /// Forward-compatibility placeholder for a response variant not known to this build.
    Unknown,
}

impl Response {
    /// Preserve the backend's busy/not-ready `None` semantics for key calls.
    pub fn into_key_result(self) -> Result<Option<KeyProcessResult>, String> {
        match self {
            Self::Key(result) => Ok(result),
            Self::Err(error) => error.into_optional(),
            _ => Err("expected a key response".into()),
        }
    }

    /// Preserve the backend's busy/not-ready `None` semantics for state calls.
    pub fn into_state(self) -> Result<Option<ImeState>, String> {
        match self {
            Self::State(state) => Ok(state),
            Self::Err(error) => error.into_optional(),
            _ => Err("expected a state response".into()),
        }
    }

    /// Preserve the backend's busy/not-ready/unsupported `None` semantics for voice calls.
    pub fn into_voice(self) -> Result<Option<VoiceView>, String> {
        match self {
            Self::Voice(view) => Ok(Some(view)),
            Self::Err(error) => error.into_optional(),
            _ => Err("expected a voice response".into()),
        }
    }
}

/// Negotiate the requested wire version, retaining it for older clients.
pub fn negotiate_protocol(protocol: u32, server_build: impl Into<String>) -> Response {
    if protocol == PROTOCOL_VERSION || Some(protocol) == PROTOCOL_VERSION.checked_sub(1) {
        Response::HelloOk {
            protocol,
            server_build: server_build.into(),
        }
    } else {
        Response::HelloErr(format!(
            "unsupported protocol {protocol}; expected {} or {}",
            PROTOCOL_VERSION,
            PROTOCOL_VERSION - 1
        ))
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Envelope<T> {
    pub seq: u64,
    pub message: T,
}

pub type RequestEnvelope = Envelope<Request>;
pub type ResponseEnvelope = Envelope<Response>;

impl RequestEnvelope {
    pub fn reply(&self, message: Response) -> ResponseEnvelope {
        Envelope {
            seq: self.seq,
            message,
        }
    }
}

#[cfg(test)]
mod tests;
