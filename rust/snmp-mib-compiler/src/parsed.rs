//! One MIB file, read by the parser alone. This is what the checks and the import lookup
//! need before the real compile.

use crate::CompileError;
use crate::limits::{MAX_NAME_BYTES, MAX_REPEATED};
use mib_rs::compile::ir::{self, Definition, OidAssignment, OidComponent};
use mib_rs::compile::{
    base_module_import_alias, definitions_that_count, lower, normalize_timestamp, parser,
};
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
    pub imports: Vec<ModuleName>,
    /// Other modules that are named only inside OIDs, as in `Module.name`.
    pub qualifiers: Vec<ModuleName>,
    /// What is wanted from modules by an old name, which stands for two modules.
    pub from_old_names: Vec<OldName>,
    /// Lines of every definition, by name.
    pub definitions: BTreeMap<Arc<str>, Vec<usize>>,
    /// The names of `definitions` that only types have.
    pub types: HashSet<Arc<str>>,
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

/// The name of another module and the line that writes it.
#[derive(Debug)]
pub(crate) struct ModuleName {
    pub module: String,
    pub line: usize,
}

/// A symbol that a module takes from another one by an old name.
#[derive(Debug)]
pub(crate) struct OldName {
    pub module: String,
    pub symbol: String,
    pub line: usize,
    /// In an import, not as `Module.name` inside an OID.
    pub imported: bool,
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
    for code in [
        DiagCode::UnknownRangeValue,
        DiagCode::NotifObjectNotObject,
        DiagCode::IndexNotObject,
        DiagCode::AugmentsNotObject,
    ] {
        config.overrides.insert(code, mib_rs::Severity::Error);
    }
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
            | DiagCode::BitsNumberNegative
            | DiagCode::BitsNumberTooLarge
    )
}

fn summarize(
    label: &str,
    document: &SourceDocument,
    bytes: &[u8],
    module: &ir::Module,
) -> Result<ParsedModule, CompileError> {
    let mut definitions: BTreeMap<Arc<str>, Vec<usize>> = BTreeMap::new();
    let mut types = HashSet::new();
    let mut other_names = HashSet::new();
    let mut starts = Vec::new();
    let mut oids: HashMap<String, usize> = HashMap::new();
    let mut written_revision = None;
    let module_start = module.range.map_or(0, |range| range.byte_range().start);
    let start_of = |definition: &Definition| definition.range().byte_range().start - module_start;
    for definition in &module.definitions {
        let name: Arc<str> = definition.name().into();
        let line = line_of(document, definition.range());
        let names = if definition.is_type() {
            &mut types
        } else {
            &mut other_names
        };
        names.insert(name.clone());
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
            // The first one counts, as for the other details of the module.
            written_revision.get_or_insert((line, identity.last_updated.as_str()));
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

    let counts = definitions_that_count(&module.definitions);
    let qualifiers = qualifiers(document, module, &counts);
    let from_old_names = from_old_names(document, module, &counts);
    let with_oid = module.definitions.iter().zip(counts);
    let with_oid = with_oid
        .filter(|(definition, counts)| *counts && !definition.is_type())
        .map(|(definition, _)| {
            let line = line_of(document, definition.range());
            (definition.name().into(), line, start_of(definition))
        })
        .collect();

    let imports = module.imports.iter().map(|import| ModuleName {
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
        qualifiers,
        from_old_names,
        definitions,
        types: &types - &other_names,
        with_oid,
        starts,
    })
}

/// Every module that is named only inside an OID, with the first line that names it.
/// `counts` tells which definitions of a repeated name are used. The labels in the other ones
/// are kept too.
fn qualifiers(document: &SourceDocument, module: &ir::Module, counts: &[bool]) -> Vec<ModuleName> {
    let mut known: HashSet<&str> = module.imports.iter().map(|i| i.module.as_str()).collect();
    known.insert(&module.name);
    let definitions = module.definitions.iter().zip(counts);
    let oids = definitions.filter_map(|(definition, counts)| {
        definition.oid().filter(|oid| *counts || has_label(oid))
    });
    let mut qualifiers = Vec::new();
    for component in oids.flat_map(|oid| &oid.components) {
        if let OidComponent::QualifiedName { module, range, .. }
        | OidComponent::QualifiedNamedNumber { module, range, .. } = component
            && known.insert(module)
        {
            qualifiers.push(ModuleName {
                module: module.clone(),
                line: line_of(document, *range),
            });
        }
    }
    qualifiers
}

fn from_old_names(document: &SourceDocument, module: &ir::Module, counts: &[bool]) -> Vec<OldName> {
    let old_name = |module: &str, symbol: &str, range, imported| {
        base_module_import_alias(module).map(|_| OldName {
            module: module.to_string(),
            symbol: symbol.to_string(),
            line: line_of(document, range),
            imported,
        })
    };
    let imports = module.imports.iter();
    let imports = imports.filter_map(|it| old_name(&it.module, &it.symbol, it.range, true));
    let definitions = module.definitions.iter().zip(counts);
    let oids = definitions.filter_map(|(definition, counts)| definition.oid().filter(|_| *counts));
    let steps = oids.flat_map(|oid| oid.components.iter().enumerate());
    let qualified = steps.filter_map(|(step, component)| match component {
        OidComponent::QualifiedName {
            module,
            name,
            range,
        } => old_name(module, name, *range, false),
        // Only the first step goes by name when it has a number too.
        OidComponent::QualifiedNamedNumber {
            module,
            name,
            range,
            ..
        } if step == 0 => old_name(module, name, *range, false),
        _ => None,
    });
    imports.chain(qualified).collect()
}

fn has_label(oid: &OidAssignment) -> bool {
    let mut steps = oid.components.iter();
    steps.any(|step| {
        matches!(
            step,
            OidComponent::NamedNumber { .. } | OidComponent::QualifiedNamedNumber { .. }
        )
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
