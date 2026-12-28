use std::fmt;

/// Errors returned by model inspection, recognizer setup, or transcription.
#[derive(Debug)]
pub enum Error {
    Io(std::io::Error),
    InvalidModel(String),
    UnsupportedStructure(String),
    ModelFileChanged(String),
    Cancelled,
    Engine(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "I/O error: {e}"),
            Self::InvalidModel(msg) => write!(f, "invalid model: {msg}"),
            Self::UnsupportedStructure(id) => write!(f, "unsupported model structure: {id}"),
            Self::ModelFileChanged(msg) => write!(f, "model file changed while open: {msg}"),
            Self::Cancelled => write!(f, "transcription cancelled"),
            Self::Engine(msg) => write!(f, "speech engine error: {msg}"),
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io(e) => Some(e),
            _ => None,
        }
    }
}

impl From<std::io::Error> for Error {
    fn from(value: std::io::Error) -> Self {
        Self::Io(value)
    }
}
