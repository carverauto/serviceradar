//! Compiles one pack with `mib-rs` and reports what it could not resolve.

use crate::CompileError;
use crate::candidates::{Extracted, extract};
use crate::closure::{Closure, Replaced, place};
use crate::library::{Library, ModuleId};
use crate::parsed::{diagnostic_config, is_syntax, line_of};
use crate::report::{Finding, FindingKind};
use mib_rs::compile::base_module_import_alias;
use mib_rs::{DiagCode, LoadError, Loader, Mib, ResolverStrictness, SourceCandidate, SourceOrigin};
use std::collections::{BTreeMap, HashMap};
use std::io;
use std::sync::Arc;

/// The modules of a closure, so that `mib-rs` never has to choose between copies. Each
/// module comes as its own text with the path of its file, so lines count from the start
/// of the module.
struct ClosureSource {
    modules: HashMap<Arc<str>, ModuleText>,
}

struct ModuleText {
    path: Arc<str>,
    text: Arc<[u8]>,
}

impl mib_rs::Source for ClosureSource {
    fn find(&self, name: &str) -> io::Result<Option<SourceCandidate>> {
        Ok(self.modules.get(name).map(|ModuleText { path, text }| {
            let origin = SourceOrigin::memory(path.clone());
            let identity = format!("{path}#{name}");
            SourceCandidate::new(identity, origin, path.clone(), text.clone())
        }))
    }

    fn list_modules(&self) -> io::Result<Vec<String>> {
        Ok(self.modules.keys().map(ToString::to_string).collect())
    }
}

/// Returns what the pack itself defines. Imported modules only help to resolve it.
pub(crate) fn resolve(
    library: &Library,
    pack: usize,
    mut closure: Closure,
    replaced: &Replaced,
    findings: &mut Vec<Finding>,
) -> Result<Extracted, CompileError> {
    let mib = loop {
        if closure.is_empty() {
            return Ok(Extracted::default());
        }
        match load(library, &closure) {
            Ok(mib) => break mib,
            Err(LoadError::MissingModules(missing)) => {
                let before = closure.len();
                closure.retain(|name, id| {
                    let missing = missing.iter().any(|missing| **missing == **name);
                    if missing && library.modules[*id].pack == pack {
                        let line = library.modules[*id].parsed.line;
                        let mut finding = library.finding(FindingKind::NothingLoaded, *id, line);
                        finding.reason = "the compiler did not accept the module".to_string();
                        findings.push(finding);
                    }
                    !missing
                });
                if closure.len() == before {
                    return Err(CompileError::internal("a module is missing without a name"));
                }
            }
            Err(error) => return Err(CompileError::internal(error.to_string())),
        }
    };

    report_replacements(library, &closure, replaced, &mib, findings);
    closure.retain(|_, id| library.modules[*id].pack == pack);
    let extracted = extract(library, &closure, &mib);
    let oid_problems = report_diagnostics(library, &closure, &mib, findings);
    for &id in closure.values() {
        report_module(library, id, &extracted, &oid_problems, findings);
    }
    Ok(extracted)
}

/// Reports each symbol that the resolver did not find in an old module, and took from the
/// module of another vendor that replaced it.
fn report_replacements(
    library: &Library,
    closure: &Closure,
    replaced: &Replaced,
    mib: &Mib,
    findings: &mut Vec<Finding>,
) {
    for (writer, old) in replaced {
        let parsed = &library.modules[*writer].parsed;
        let Some(new) = base_module_import_alias(old) else {
            continue;
        };
        let (Some(&id), Some(module), Some(reader)) =
            (closure.get(new), mib.module(new), mib.module(&parsed.name))
        else {
            continue;
        };
        for wanted in parsed.from_old_names.iter().filter(|it| it.module == *old) {
            let symbol = &wanted.symbol;
            let is_taken = if wanted.imported {
                let import = reader.import_resolution(symbol);
                import.is_some_and(|import| import.selected_path.first() == Some(&module.id()))
            } else {
                let in_old = mib.module(old).and_then(|old| old.node(symbol));
                in_old.is_none() && module.node(symbol).is_some()
            };
            if is_taken {
                let kind = FindingKind::ImportFromOtherPack;
                let mut finding = library.finding(kind, *writer, wanted.line);
                finding.name = old.as_str().into();
                let place = place(library, Some(id));
                finding.reason = format!("{symbol} is not in it and is taken from {new} {place}");
                findings.push(finding);
            }
        }
    }
}

fn load(library: &Library, closure: &Closure) -> Result<Mib, LoadError> {
    let modules = closure.iter().map(|(name, id)| {
        let module = &library.modules[*id];
        let file = &library.files[module.file];
        let text = ModuleText {
            path: file.path.clone(),
            text: Arc::from(&file.bytes[module.parsed.span.clone()]),
        };
        (name.clone(), text)
    });
    let source = ClosureSource {
        modules: modules.collect(),
    };
    Loader::new()
        .source(Box::new(source))
        .modules(closure.keys().map(ToString::to_string))
        .resolver_strictness(ResolverStrictness::Permissive)
        .diagnostic_config(diagnostic_config())
        .load()
}

/// Reports everything except definitions without an OID. For those it returns the message
/// by module and byte position in the module.
fn report_diagnostics(
    library: &Library,
    own: &Closure,
    mib: &Mib,
    findings: &mut Vec<Finding>,
) -> BTreeMap<(ModuleId, usize), String> {
    let mut oid_problems = BTreeMap::new();
    for diagnostic in mib.diagnostics() {
        let module = diagnostic.module.as_deref();
        let Some(&id) = module.and_then(|name| own.get(name)) else {
            continue;
        };
        let kind = match diagnostic.code {
            DiagCode::OidOrphan | DiagCode::OidRecursive => {
                let start = diagnostic.range.map_or(0, |range| range.byte_range().start);
                oid_problems.insert((id, start), diagnostic.message.clone());
                continue;
            }
            DiagCode::ImportNotFound => FindingKind::MissingImport,
            DiagCode::TypeUnknown
            | DiagCode::TypeCycle
            | DiagCode::IndexUnresolved
            | DiagCode::IndexNotObject
            | DiagCode::AugmentsNotObject
            | DiagCode::ObjectsUnresolved
            | DiagCode::NotifObjectNotObject
            | DiagCode::UnknownRangeValue => FindingKind::UnresolvedReference,
            code if is_syntax(code) => FindingKind::ParseError,
            _ => continue,
        };
        let parsed = &library.modules[id].parsed;
        let line = diagnostic
            .range
            .and_then(|range| Some(line_of(mib.source(range.source())?, range)))
            .map_or(parsed.line, |line| parsed.file_line(line));
        let mut finding = library.finding(kind, id, line);
        finding.reason = diagnostic.message.clone();
        findings.push(finding);
    }
    oid_problems
}

fn report_module(
    library: &Library,
    id: ModuleId,
    extracted: &Extracted,
    oid_problems: &BTreeMap<(ModuleId, usize), String>,
    findings: &mut Vec<Finding>,
) {
    let parsed = &library.modules[id].parsed;

    for (name, lines) in &parsed.definitions {
        let [first, .., last] = lines.as_slice() else {
            continue;
        };
        let mut finding = library.finding(FindingKind::DuplicateName, id, *last);
        finding.name = name.clone();
        let used = if parsed.types.contains(name) {
            "only the last one that can be read is used"
        } else {
            "only the last one with an OID that can be read and SMIv1 traps get an OID"
        };
        let times = lines.len();
        finding.reason = format!("defined {times} times, first in line {first}; {used}");
        findings.push(finding);
    }

    // The message belongs to a position inside the definition.
    let mut without_oid = 0;
    for (name, line, start) in &parsed.with_oid {
        let next = parsed.starts.partition_point(|other| other <= start);
        let end = parsed.starts.get(next).copied().unwrap_or(usize::MAX);
        let message = oid_problems.range((id, *start)..(id, end)).next();
        // A trap and another definition can have one name, so the name alone is not enough.
        if message.is_none() && extracted.has_oid(id, name) {
            continue;
        }
        without_oid += 1;
        let mut finding = library.finding(FindingKind::UnresolvedObject, id, *line);
        finding.name = name.clone();
        finding.reason = message.map_or_else(
            || "a definition above it has no OID".to_string(),
            |(_, message)| message.clone(),
        );
        findings.push(finding);
    }

    if without_oid == parsed.with_oid.len() {
        let mut finding = library.finding(FindingKind::NothingLoaded, id, parsed.line);
        finding.reason = if parsed.definitions.is_empty() {
            "the module has no definition that can be read"
        } else if parsed.with_oid.is_empty() {
            "the module defines only types"
        } else {
            "no definition of the module has an OID"
        }
        .to_string();
        findings.push(finding);
    }
}
