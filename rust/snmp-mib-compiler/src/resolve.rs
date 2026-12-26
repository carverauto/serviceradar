//! Compiles one pack with `mib-rs` and reports what it could not resolve.

use crate::CompileError;
use crate::candidates::{Extracted, extract};
use crate::closure::Closure;
use crate::library::{Library, ModuleId, SourceFile};
use crate::parsed::{diagnostic_config, is_syntax, line_of};
use crate::report::{Finding, FindingKind};
use mib_rs::{DiagCode, LoadError, Loader, Mib, ResolverStrictness, SourceCandidate, SourceOrigin};
use std::collections::{BTreeMap, HashMap};
use std::io;
use std::sync::Arc;

/// The modules of a closure, so that `mib-rs` never has to choose between copies. Each
/// module comes as its file with every other byte blanked, so that offsets and lines stay.
struct ClosureSource {
    files: HashMap<Arc<str>, SourceFile>,
}

impl mib_rs::Source for ClosureSource {
    fn find(&self, name: &str) -> io::Result<Option<SourceCandidate>> {
        Ok(self.files.get(name).map(|file| {
            let path = file.path.clone();
            let origin = SourceOrigin::memory(path.clone());
            let identity = format!("{path}#{name}");
            SourceCandidate::new(identity, origin, path, file.bytes.clone())
        }))
    }

    fn list_modules(&self) -> io::Result<Vec<String>> {
        Ok(self.files.keys().map(ToString::to_string).collect())
    }
}

/// Returns what the pack itself defines. Imported modules only help to resolve it.
pub(crate) fn resolve(
    library: &Library,
    pack: usize,
    mut closure: Closure,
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

    closure.retain(|_, id| library.modules[*id].pack == pack);
    let extracted = extract(library, &closure, &mib);
    let oid_problems = report_diagnostics(library, &closure, &mib, findings);
    for &id in closure.values() {
        report_module(library, id, &extracted, &oid_problems, findings);
    }
    Ok(extracted)
}

fn load(library: &Library, closure: &Closure) -> Result<Mib, LoadError> {
    let files = closure.iter().map(|(name, id)| {
        let module = &library.modules[*id];
        let file = &library.files[module.file];
        let span = &module.parsed.span;
        let bytes = file.bytes.iter().enumerate().map(|(at, &byte)| {
            let kept = span.contains(&at) || matches!(byte, b'\n' | b'\r');
            if kept { byte } else { b' ' }
        });
        let path = file.path.clone();
        (
            name.clone(),
            SourceFile {
                path,
                bytes: bytes.collect(),
            },
        )
    });
    let source = ClosureSource {
        files: files.collect(),
    };
    Loader::new()
        .source(Box::new(source))
        .modules(closure.keys().map(ToString::to_string))
        .resolver_strictness(ResolverStrictness::Permissive)
        .diagnostic_config(diagnostic_config())
        .load()
}

/// Reports everything except definitions without an OID. For those it returns the message
/// by module and line.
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
        let line = diagnostic
            .range
            .and_then(|range| Some(line_of(mib.source(range.source())?, range)))
            .unwrap_or(1);
        let kind = match diagnostic.code {
            DiagCode::OidOrphan | DiagCode::OidRecursive | DiagCode::TrapNumberOverflow => {
                oid_problems.insert((id, line), diagnostic.message.clone());
                continue;
            }
            DiagCode::ImportNotFound => FindingKind::MissingImport,
            DiagCode::TypeUnknown
            | DiagCode::TypeCycle
            | DiagCode::IndexUnresolved
            | DiagCode::ObjectsUnresolved
            | DiagCode::UnknownRangeValue => FindingKind::UnresolvedReference,
            code if is_syntax(code) => FindingKind::ParseError,
            _ => continue,
        };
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
        finding.reason = format!(
            "defined {} times, first in line {first}; an OID only comes from the last one",
            lines.len()
        );
        findings.push(finding);
    }

    // The message belongs to a line inside the definition.
    let mut starts: Vec<usize> = parsed.definitions.values().flatten().copied().collect();
    starts.sort_unstable();
    let mut without_oid = 0;
    for (name, line) in &parsed.with_oid {
        if extracted.has_oid(id, name) {
            continue;
        }
        without_oid += 1;
        let next = starts.partition_point(|start| start <= line);
        let end = starts.get(next).copied().unwrap_or(usize::MAX);
        let message = oid_problems
            .range((id, *line)..(id, end.max(line + 1)))
            .next();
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
