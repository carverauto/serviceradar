use std::fmt;

/// Why a compile ended without a catalog. Problems in single modules do not end a
/// compile, they are in the report.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CompileError(CompileErrorKind);

/// Detailed classification of a [`CompileError`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum CompileErrorKind {
    /// The manifest, or a list that it names, cannot be used.
    Manifest(String),
    /// A file cannot be read.
    Io(String),
    /// There is not enough memory to read a file.
    OutOfMemory,
    /// The input is larger or more tangled than the compiler accepts.
    Limit {
        /// What is limited, for example "module count".
        limit: &'static str,
        max: u64,
        /// The file or module that goes over the limit.
        place: String,
    },
    /// The compiler itself failed.
    Internal(String),
}

impl CompileError {
    pub(crate) fn manifest(message: impl Into<String>) -> Self {
        Self(CompileErrorKind::Manifest(message.into()))
    }

    pub(crate) fn io(path: &std::path::Path, error: &std::io::Error) -> Self {
        Self(match error.kind() {
            std::io::ErrorKind::OutOfMemory => CompileErrorKind::OutOfMemory,
            _ => CompileErrorKind::Io(format!("{}: {error}", path.display())),
        })
    }

    pub(crate) fn limit(limit: &'static str, max: usize, place: impl Into<String>) -> Self {
        Self(CompileErrorKind::Limit {
            limit,
            max: max as u64,
            place: place.into(),
        })
    }

    pub(crate) fn internal(message: impl Into<String>) -> Self {
        Self(CompileErrorKind::Internal(message.into()))
    }

    pub fn kind(&self) -> &CompileErrorKind {
        &self.0
    }
}

impl fmt::Display for CompileError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.0 {
            CompileErrorKind::Manifest(message) => write!(f, "manifest: {message}"),
            CompileErrorKind::Io(message) => write!(f, "cannot read {message}"),
            CompileErrorKind::OutOfMemory => write!(f, "there is not enough memory"),
            CompileErrorKind::Limit { limit, max, place } => {
                write!(f, "{place}: the limit for {limit} is {max}")
            }
            CompileErrorKind::Internal(message) => write!(f, "compiler failure: {message}"),
        }
    }
}

impl std::error::Error for CompileError {}
