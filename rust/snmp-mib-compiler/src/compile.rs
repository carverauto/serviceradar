use crate::candidates::Extracted;
use crate::library::Library;
use crate::manifest::Manifest;
use crate::names::Names;
use crate::report::Report;
use crate::{CompileError, closure, detail, resolve};

const REPORT_VERSION: u32 = 1;

/// The files that a compile produces.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Output {
    catalog: Vec<u8>,
    detail: Vec<u8>,
    report: Vec<u8>,
}

impl Output {
    /// The hot file, for `snmp_mib::Catalog`.
    pub fn catalog(&self) -> &[u8] {
        &self.catalog
    }

    /// Modules and OIDs with their descriptions, one JSON object per line.
    pub fn detail(&self) -> &[u8] {
        &self.detail
    }

    /// JSON. Its `findings` list everything that could not be used.
    pub fn report(&self) -> &[u8] {
        &self.report
    }
}

/// Compiles each output pack, using import-only packs to resolve dependencies.
///
/// Packs are compiled one after another, because vendors reuse module names and `mib-rs`
/// can only hold one module of a name.
pub fn compile(manifest: &Manifest) -> Result<Output, CompileError> {
    let mut library = Library::read(manifest)?;
    let mut names = Names::new(manifest.severities()?);
    let mut findings = Vec::new();
    let mut modules = Vec::new();
    for pack in 0..manifest.packs.len() {
        if library.pack(pack).import_only {
            continue;
        }
        let (closure, replaced) = closure::closure(&mut library, pack, &mut findings)?;
        let extracted: Extracted =
            resolve::resolve(&library, pack, closure, &replaced, &mut findings)?;
        for candidate in extracted.candidates {
            names.add(&library, candidate);
        }
        modules.extend(extracted.modules);
    }

    let enterprises = manifest.enterprise_numbers()?;
    let (definitions, entries) = names.finish(&library, enterprises, &mut findings);
    findings.extend(library.take_findings());
    findings.sort();
    findings.dedup();
    modules.sort();

    let report = Report {
        version: REPORT_VERSION,
        modules: modules.len(),
        oids: definitions.len(),
        findings,
    };
    let internal = |error: String| CompileError::internal(error);
    Ok(Output {
        catalog: snmp_mib::write_catalog(&definitions).map_err(|e| internal(e.to_string()))?,
        detail: detail::write(&modules, &entries)?,
        report: serde_json::to_vec_pretty(&report).map_err(|e| internal(e.to_string()))?,
    })
}
