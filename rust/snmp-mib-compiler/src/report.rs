use serde::Serialize;
use std::sync::Arc;

/// What was found, for programs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum FindingKind {
    /// No object, notification or other OID came from this module or unparseable file. There
    /// is one for each.
    NothingLoaded,
    /// The text is not valid here. In a module, reading went on at the next definition.
    /// Without a module name, it went on at the next module, if the file has one.
    ParseError,
    /// The manifest and the file do not have the same modules.
    ModuleMismatch,
    /// The pack uses another copy of this module, possibly from the same file.
    DuplicateModule,
    /// `LAST-UPDATED` is not a date, so the module counts as having no revision.
    InvalidRevision,
    MissingImport,
    /// An import or OID qualifier needed a module from an unrelated pack. This also covers
    /// symbols that an import, OID or conformance clause took from an unrelated pack's
    /// replacement for the named module.
    ImportFromOtherPack,
    /// The import was resolved against another copy of the module than the pack of the
    /// importing module has, because one compile holds one copy of each module. The
    /// importing module can itself be a copy with the text of the one that is used.
    ImportFromOtherCopy,
    /// A definition has no OID, so it is not in the catalog.
    UnresolvedObject,
    /// A definition refers to a type or object that does not exist.
    UnresolvedReference,
    /// A module defines a name more than once.
    DuplicateName,
    /// Another name for the same OID is in the catalog.
    NameConflict,
    /// The severity list names a notification that the output does not have.
    UnusedSeverity,
}

/// One line of the report. Equal findings are written once.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize)]
pub(crate) struct Finding {
    pub kind: FindingKind,
    pub pack: Arc<str>,
    pub file: Arc<str>,
    pub line: usize,
    #[serde(skip_serializing_if = "str::is_empty")]
    pub module: Arc<str>,
    #[serde(skip_serializing_if = "str::is_empty")]
    pub name: Arc<str>,
    pub reason: String,
}

/// What a compile produced and what it could not use.
#[derive(Debug, Serialize)]
pub(crate) struct Report {
    pub version: u32,
    pub modules: usize,
    pub oids: usize,
    pub findings: Vec<Finding>,
}
