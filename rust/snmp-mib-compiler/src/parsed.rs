//! One MIB file, read by the parser alone. This is what the checks and the import lookup
//! need before the real compile.

use crate::CompileError;
use crate::limits::{MAX_NAME_BYTES, MAX_REPEATED};
use mib_rs::compile::ir::{self, Definition, OidAssignment, OidComponent};
use mib_rs::compile::{lower, normalize_timestamp, parser};
use mib_rs::{DiagCode, Diagnostic, DiagnosticConfig, SourceDocument, SourceOrigin, SourceSet};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ops::Range;
use std::sync::Arc;

/// A module as written, with nothing resolved.
#[derive(Debug)]
pub(crate) struct ParsedModule {
    pub name: Arc<str>,
    pub line: usize,
    /// `LAST-UPDATED` as `YYYYMMDDhhmmZ`, or empty.
    pub revision: Arc<str>,
    /// Line and text of a `LAST-UPDATED` that is not a date.
    pub invalid_revision: Option<(usize, String)>,
    /// SHA-256 of the module text. Copies with the same text are one copy.
    pub digest: [u8; 32],
    /// Bytes of the module in its file.
    pub span: Range<usize>,
    pub imports: Vec<Import>,
    /// Lines of every definition, by name.
    pub definitions: BTreeMap<Arc<str>, Vec<usize>>,
    /// Name, line and byte position in the module of each definition that should have an
    /// OID: the last one with an OID of each name, and every SMIv1 trap.
    pub with_oid: Vec<(Arc<str>, usize, usize)>,
    /// Byte position in the module of every definition, in order.
    pub starts: Vec<usize>,
}

impl ParsedModule {
    /// The line in the file of a line in the text of the module alone.
    pub fn file_line(&self, line: usize) -> usize {
        self.line - 1 + line
    }
}

#[derive(Debug)]
pub(crate) struct Import {
    pub module: String,
    pub line: usize,
}

/// The modules of a file, and what the parser said about text outside a module.
#[derive(Debug, Default)]
pub(crate) struct ParsedFile {
    pub modules: Vec<ParsedModule>,
    pub outside: Vec<(usize, String)>,
}

pub(crate) fn diagnostic_config() -> DiagnosticConfig {
    let mut config = DiagnosticConfig::quiet();
    config.fail_at = mib_rs::Severity::Fatal;
    config
        .overrides
        .insert(DiagCode::UnknownRangeValue, mib_rs::Severity::Error);
    config
        .overrides
        .insert(DiagCode::NotifObjectNotObject, mib_rs::Severity::Error);
    config
}

pub(crate) fn line_of(document: &SourceDocument, range: mib_rs::SourceRange) -> usize {
    document
        .line_column(range.start())
        .map_or(1, |(line, _)| line)
}

/// `label` names the file in errors.
pub(crate) fn parse(label: &str, bytes: Arc<[u8]>) -> Result<ParsedFile, CompileError> {
    if bytes.iter().all(u8::is_ascii_whitespace) {
        return Ok(outside(1, "the file is empty"));
    }
    if bytes.contains(&0) {
        return Ok(outside(1, "the file is not text"));
    }
    let internal = |error| CompileError::internal(format!("{label}: {error}"));
    let mut sources = SourceSet::new();
    let id = sources
        .insert(SourceOrigin::memory(label), label, bytes.clone())
        .map_err(internal)?;
    let Some(document) = sources.get(id) else {
        return Ok(ParsedFile::default());
    };

    let config = diagnostic_config();
    let long_names = parser::names_longer_than(document, MAX_NAME_BYTES);
    let mut file = ParsedFile::default();
    for module in parser::parse(document, &config) {
        if module.name.is_none() {
            let errors = module.diagnostics.iter().filter(|d| is_syntax(d.code));
            file.outside
                .extend(errors.map(|error| located(document, error)));
            continue;
        }
        let module = lower::lower(module, document, &config);
        let bytes_of_module = module
            .range
            .map_or(0..bytes.len(), |range| range.byte_range());
        let mut long_names = long_names.iter();
        if let Some(name) =
            long_names.find(|name| bytes_of_module.contains(&name.byte_range().start))
        {
            let place = format!("{label}, line {}", line_of(document, *name));
            return Err(CompileError::limit(
                "name length in bytes",
                MAX_NAME_BYTES,
                place,
            ));
        }
        file.modules
            .push(summarize(label, document, &bytes, &module)?);
    }
    Ok(file)
}

fn outside(line: usize, reason: &str) -> ParsedFile {
    ParsedFile {
        modules: Vec::new(),
        outside: vec![(line, reason.to_string())],
    }
}

fn located(document: &SourceDocument, diagnostic: &Diagnostic) -> (usize, String) {
    let line = diagnostic.range.map_or(1, |range| line_of(document, range));
    (line, diagnostic.message.clone())
}

/// Whether a diagnostic says that text could not be read as written.
pub(crate) fn is_syntax(code: DiagCode) -> bool {
    matches!(
        code,
        DiagCode::ParseError
            | DiagCode::UnexpectedCharacter
            | DiagCode::UnterminatedString
            | DiagCode::UnterminatedHexBinStr
            | DiagCode::MissingHexBinSuffix
            | DiagCode::InvalidU32
            | DiagCode::InvalidI64
            | DiagCode::InvalidHexRange
    )
}

fn summarize(
    label: &str,
    document: &SourceDocument,
    bytes: &[u8],
    module: &ir::Module,
) -> Result<ParsedModule, CompileError> {
    let mut definitions: BTreeMap<Arc<str>, Vec<usize>> = BTreeMap::new();
    let mut starts = Vec::new();
    let mut oids: HashMap<String, usize> = HashMap::new();
    let mut written_revision = None;
    let module_start = module.range.map_or(0, |range| range.byte_range().start);
    let start_of = |definition: &Definition| definition.range().byte_range().start - module_start;
    for definition in &module.definitions {
        let name: Arc<str> = definition.name().into();
        let line = line_of(document, definition.range());
        definitions.entry(name).or_default().push(line);
        starts.push(start_of(definition));
        let oid = match definition {
            Definition::Notification(ir::Notification {
                trap_info: Some(trap),
                ..
            }) => Some(format!("{} 0 {}", trap.enterprise, trap.trap_number)),
            // An OID that cannot be read has no steps. It is no repetition of another one.
            _ => definition
                .oid()
                .filter(|oid| !oid.components.is_empty())
                .map(written_oid),
        };
        if let Some(oid) = oid {
            *oids.entry(oid).or_default() += 1;
        }
        if let Definition::ModuleIdentity(identity) = definition {
            written_revision = Some((line, identity.last_updated.as_str()));
        }
    }

    let too_many = |limit| {
        let place = format!("{label}, module {}", module.name);
        Err(CompileError::limit(limit, MAX_REPEATED, place))
    };
    if definitions
        .values()
        .map(|lines| lines.len() - 1)
        .sum::<usize>()
        > MAX_REPEATED
    {
        return too_many("repeated names");
    }
    if oids.values().map(|count| count - 1).sum::<usize>() > MAX_REPEATED {
        return too_many("repeated OIDs");
    }

    // Only the last definition of a name with an OID counts, and one whose OID cannot be read
    // only when no other one can be read. SMIv1 traps have no OID.
    let has_steps = |definition: &&Definition| {
        definition
            .oid()
            .is_some_and(|oid| !oid.components.is_empty())
    };
    let readable = module.definitions.iter().filter(has_steps);
    let readable: HashSet<&str> = readable.map(Definition::name).collect();
    let mut seen = HashSet::new();
    let mut with_oid: Vec<_> = module
        .definitions
        .iter()
        .rev()
        .filter(|definition| !matches!(definition, Definition::TypeDef(_)))
        .filter(|definition| {
            let counts = has_steps(definition) || !readable.contains(definition.name());
            definition.oid().is_none() || (counts && seen.insert(definition.name()))
        })
        .map(|definition| {
            let line = line_of(document, definition.range());
            (definition.name().into(), line, start_of(definition))
        })
        .collect();
    with_oid.reverse();

    let imports = module.imports.iter().map(|import| Import {
        module: import.module.clone(),
        line: line_of(document, import.range),
    });
    let revision = written_revision.map_or_else(String::new, |(_, date)| normalize_timestamp(date));
    let invalid_revision = written_revision
        .filter(|(_, date)| revision.is_empty() && !date.is_empty())
        .map(|(line, date)| (line, date.to_string()));
    let span = module
        .range
        .map_or(0..bytes.len(), |range| range.byte_range());
    Ok(ParsedModule {
        name: module.name.as_str().into(),
        line: module.range.map_or(1, |range| line_of(document, range)),
        revision: revision.into(),
        invalid_revision,
        digest: Sha256::digest(&bytes[span.clone()]).into(),
        span,
        imports: imports.collect(),
        definitions,
        with_oid,
        starts,
    })
}

/// The steps that decide the OID: the number, except at the first step, which goes by name.
fn written_oid(oid: &OidAssignment) -> String {
    let parts = oid.components.iter().enumerate();
    let parts = parts.map(|(step, component)| match component {
        OidComponent::NamedNumber { name, number, .. } if step == 0 => format!("{name}({number})"),
        OidComponent::QualifiedNamedNumber { module, name, .. } if step == 0 => {
            format!("{module}.{name}")
        }
        OidComponent::Name { name, .. } => name.clone(),
        OidComponent::QualifiedName { module, name, .. } => format!("{module}.{name}"),
        OidComponent::Number { value, .. } => value.to_string(),
        OidComponent::NamedNumber { number, .. }
        | OidComponent::QualifiedNamedNumber { number, .. } => number.to_string(),
    });
    parts.collect::<Vec<_>>().join(" ")
}
