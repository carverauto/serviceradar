//! The modules that a pack is compiled with: its own and everything they import.

use crate::CompileError;
use crate::library::{Library, ModuleId};
use crate::manifest::PackClass;
use crate::report::{Finding, FindingKind};
use mib_rs::compile::base_module_import_alias;
use mib_rs::compile::lower::base_modules::is_base_module;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::sync::Arc;

/// One module for each name, because `mib-rs` knows modules by name only.
pub(crate) type Closure = BTreeMap<Arc<str>, ModuleId>;

/// Looks an import up in the pack of the module that imports it, then in the standard
/// modules, then in the other packs in manifest order. The last case is reported, and so
/// are an import that has to use another copy than its own pack has and an import from a
/// module that no pack has.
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
    let mut found: HashMap<(usize, String), Option<(ModuleId, bool)>> = HashMap::new();
    while let Some(importer) = pending.pop() {
        let wanted: BTreeSet<(String, usize)> = library.modules[importer]
            .parsed
            .imports
            .iter()
            .map(|import| (import.module.clone(), import.line))
            .collect();
        let from = library.modules[importer].pack;
        for (name, line) in wanted {
            let key = (from, name);
            let result = match found.get(&key) {
                Some(result) => *result,
                None => {
                    let result = find(library, from, &key.1)?;
                    found.insert(key.clone(), result);
                    result
                }
            };
            let name = &key.1;
            let report = |kind, reason: String| {
                let mut finding = library.finding(kind, importer, line);
                finding.name = name.as_str().into();
                finding.reason = reason;
                finding
            };
            let Some((id, foreign)) = result else {
                let alias = base_module_import_alias(name);
                let built_in = is_base_module(name) || alias.is_some_and(is_base_module);
                if from == pack && !built_in {
                    let reason = format!("no pack has the module {name}");
                    findings.push(report(FindingKind::MissingImport, reason));
                }
                continue;
            };
            let module = library.modules[id].parsed.name.clone();
            let place = |id: ModuleId| {
                let module = &library.modules[id];
                let file = &library.files[module.file].path;
                format!("pack {}, file {file}", library.pack_name(module.pack))
            };
            let used = closure.get(&module).copied();
            let digest = |id: ModuleId| library.modules[id].parsed.digest;
            if let Some(used) = used.filter(|&used| digest(used) != digest(id)) {
                let reason = format!(
                    "the copy in {} is used, not the one in {}",
                    place(used),
                    place(id)
                );
                findings.push(report(FindingKind::ImportFromOtherCopy, reason));
                continue;
            }
            if foreign {
                let reason = format!("the module was found in {}", place(id));
                findings.push(report(FindingKind::ImportFromOtherPack, reason));
            }
            if used.is_none() {
                closure.insert(module, id);
                pending.push(id);
            }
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
    let names = [Some(name), base_module_import_alias(name)];
    for name in names.into_iter().flatten() {
        if let Some(id) = library.in_pack(pack, name)? {
            return Ok(Some((id, false)));
        }
        for (other, class) in library.other_packs(pack) {
            let foreign = class != PackClass::Standard;
            if foreign && is_base_module(name) {
                break;
            }
            if let Some(id) = library.in_pack(other, name)? {
                return Ok(Some((id, foreign)));
            }
        }
    }
    Ok(None)
}
