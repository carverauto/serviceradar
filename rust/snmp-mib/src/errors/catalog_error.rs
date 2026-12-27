use std::fmt;

/// Why a catalog could not be written or opened.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogError(CatalogErrorKind);

/// Detailed classification of a [`CatalogError`].
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum CatalogErrorKind {
    /// The file could not be read.
    Io(String),
    /// The file does not start like a catalog.
    NotACatalog,
    /// The file has a format version that this reader does not know.
    UnsupportedVersion(u32),
    /// A check of the file content failed. The text names the check.
    Damaged(&'static str),
    /// A definition has no name, or an OID that is empty or too long.
    InvalidDefinition(String),
    /// Two definitions have the same OID.
    DuplicateOid(String),
    /// The catalog does not fit the 32-bit offsets of the format.
    TooLarge,
}

impl CatalogError {
    pub(crate) fn new(kind: CatalogErrorKind) -> Self {
        Self(kind)
    }

    pub(crate) fn damaged(check: &'static str) -> Self {
        Self(CatalogErrorKind::Damaged(check))
    }

    pub fn kind(&self) -> &CatalogErrorKind {
        &self.0
    }
}

impl fmt::Display for CatalogError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.0 {
            CatalogErrorKind::Io(error) => write!(f, "cannot read the catalog: {error}"),
            CatalogErrorKind::NotACatalog => write!(f, "the file is not a MIB catalog"),
            CatalogErrorKind::UnsupportedVersion(version) => {
                write!(f, "catalog format version {version} is not supported")
            }
            CatalogErrorKind::Damaged(check) => write!(f, "the catalog is damaged: {check}"),
            CatalogErrorKind::InvalidDefinition(name) => {
                write!(f, "definition {name:?} has no name or no usable OID")
            }
            CatalogErrorKind::DuplicateOid(name) => {
                write!(f, "definition {name:?} repeats an OID")
            }
            CatalogErrorKind::TooLarge => write!(f, "the catalog is larger than its format allows"),
        }
    }
}

impl std::error::Error for CatalogError {}
