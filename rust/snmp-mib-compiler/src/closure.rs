//! The modules that a pack is compiled with: its own and everything they import.

use crate::CompileError;
use crate::library::{Library, ModuleId};
use crate::manifest::PackClass;
use crate::report::{Finding, FindingKind};
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;

/// One module for each name, because `mib-rs` knows modules by name only.
pub(crate) type Closure = BTreeMap<Arc<str>, ModuleId>;

/// Modules that `mib-rs` carries itself, for collections without the standard ones.
const BUILT_IN: [&str; 7] = [
    "SNMPv2-SMI",
    "SNMPv2-TC",
    "SNMPv2-CONF",
    "RFC1155-SMI",
    "RFC1065-SMI",
    "RFC-1212",
    "RFC-1215",
];

/// Old names that `mib-rs` accepts for another module, which then has to be loaded.
const RENAMED: [(&str, &str); 2] = [
    ("RFC1315-MIB", "FRAME-RELAY-DTE-MIB"),
    ("RFC-1213", "RFC1213-MIB"),
];

/// Looks an import up in the pack of the module that imports it, then in the standard
/// modules, then in the other packs in manifest order. The last case is reported.
pub(crate) fn closure(
    library: &mut Library,
    pack: usize,
    findings: &mut Vec<Finding>,
) -> Result<Closure, CompileError> {
    let mut closure: Closure = library
        .modules_of(pack)
        .map(|id| (library.modules[id].parsed.name.clone(), id))
        .collect();
    let mut pending: Vec<ModuleId> = closure.values().copied().collect();
    let mut missing: BTreeSet<String> = BTreeSet::new();
    while let Some(importer) = pending.pop() {
        let mut wanted: BTreeMap<String, usize> = BTreeMap::new();
        for import in &library.modules[importer].parsed.imports {
            wanted.entry(import.module.clone()).or_insert(import.line);
        }
        for (name, line) in wanted {
            if closure.contains_key(name.as_str()) || missing.contains(&name) {
                continue;
            }
            let Some((id, foreign)) = find(library, library.modules[importer].pack, &name)? else {
                missing.insert(name);
                continue;
            };
            if foreign {
                let mut finding = library.finding(FindingKind::ImportFromOtherPack, importer, line);
                let found = &library.modules[id];
                finding.name = name.as_str().into();
                finding.reason = format!(
                    "the module was found in pack {}, file {}",
                    library.pack_name(found.pack),
                    library.files[found.file].path
                );
                findings.push(finding);
            }
            closure.insert(library.modules[id].parsed.name.clone(), id);
            pending.push(id);
        }
    }
    Ok(closure)
}

/// The module and whether it comes from an unrelated pack.
fn find(
    library: &mut Library,
    pack: usize,
    name: &str,
) -> Result<Option<(ModuleId, bool)>, CompileError> {
    let renamed = RENAMED.iter().find(|(old, _)| *old == name);
    let names = [Some(name), renamed.map(|(_, new)| *new)];
    for name in names.into_iter().flatten() {
        if let Some(id) = library.in_pack(pack, name)? {
            return Ok(Some((id, false)));
        }
        for (other, class) in library.other_packs(pack) {
            let foreign = class != PackClass::Standard;
            if foreign && BUILT_IN.contains(&name) {
                break;
            }
            if let Some(id) = library.in_pack(other, name)? {
                return Ok(Some((id, foreign)));
            }
        }
    }
    Ok(None)
}
