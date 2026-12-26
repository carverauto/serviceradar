//! The modules that a pack is compiled with: its own and everything they import.

use crate::CompileError;
use crate::library::{Library, ModuleId};
use crate::manifest::PackClass;
use crate::report::{Finding, FindingKind};
use mib_rs::compile::base_module_import_alias;
use mib_rs::compile::lower::base_modules::is_base_module;
use std::collections::{BTreeMap, HashMap};
use std::sync::Arc;

/// One module for each name, because `mib-rs` knows modules by name only.
pub(crate) type Closure = BTreeMap<Arc<str>, ModuleId>;

/// The module that an import of `name` reads, by the rule of the `mib-rs` resolver.
pub(crate) fn imported(closure: &Closure, name: &str) -> Option<ModuleId> {
    let alias = || base_module_import_alias(name).and_then(|alias| closure.get(alias));
    closure.get(name).or_else(alias).copied()
}

/// Looks an import up in the pack of the module that imports it, then in the standard
/// modules, then in the other packs in manifest order. The last case is reported, and so
/// is an import that has to use another copy than its own pack has.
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
        let mut wanted: BTreeMap<String, usize> = BTreeMap::new();
        for import in &library.modules[importer].parsed.imports {
            wanted.entry(import.module.clone()).or_insert(import.line);
        }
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
            let Some((id, foreign)) = result else {
                continue;
            };
            let module = library.modules[id].parsed.name.clone();
            let place = |id: ModuleId| {
                let module = &library.modules[id];
                let file = &library.files[module.file].path;
                format!("pack {}, file {file}", library.pack_name(module.pack))
            };
            match closure.get(&module) {
                Some(&used)
                    if library.modules[used].parsed.digest == library.modules[id].parsed.digest => {
                }
                Some(&used) => {
                    let mut finding =
                        library.finding(FindingKind::ImportFromOtherCopy, importer, line);
                    finding.name = key.1.as_str().into();
                    finding.reason = format!(
                        "the copy in {} is used, not the one in {}",
                        place(used),
                        place(id)
                    );
                    findings.push(finding);
                }
                None => {
                    if foreign {
                        let mut finding =
                            library.finding(FindingKind::ImportFromOtherPack, importer, line);
                        finding.name = key.1.as_str().into();
                        finding.reason = format!("the module was found in {}", place(id));
                        findings.push(finding);
                    }
                    closure.insert(module, id);
                    pending.push(id);
                }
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
