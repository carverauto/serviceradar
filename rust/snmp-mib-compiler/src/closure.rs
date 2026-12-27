//! The modules that a pack is compiled with: its own and everything they name.

use crate::CompileError;
use crate::library::{Library, ModuleId};
use crate::manifest::PackClass;
use crate::parsed::ModuleName;
use crate::report::{Finding, FindingKind};
use mib_rs::compile::base_module_import_alias;
use mib_rs::compile::lower::base_modules::is_base_module;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::Arc;

/// One module for each name, because `mib-rs` knows modules by name only.
pub(crate) type Closure = BTreeMap<Arc<str>, ModuleId>;

/// The module that a name stands for. There is none when `mib-rs` brings the module itself,
/// or when an old name stands only for the module that replaced it.
type Meaning = Option<ModuleId>;

/// What a module name leads to from one pack. An old name leads to two modules.
#[derive(Clone, Default)]
struct Found {
    meanings: Vec<(Arc<str>, Meaning)>,
    /// The module that replaced an old one, when only the old one is here.
    absent: Option<Arc<str>>,
    /// The modules are in an unrelated pack.
    foreign: bool,
}

/// A module name that a module writes.
#[derive(Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Wanted {
    module: String,
    line: usize,
    /// In an import, not only as `Module.name` inside an OID.
    imported: bool,
}

/// Looks a module name up in the pack of the module that writes it, then in the standard
/// modules, then in the other packs in manifest order. The last case is reported, and so
/// are a name that has to mean another copy than its own pack has and an import from a
/// module that no pack has.
///
/// The first module that uses a name decides what it means. The modules of the pack come
/// first, then the standard modules and then the others, so that no other vendor decides
/// what a name of this pack means. A module that the compiler brings has names that need no
/// import, so it always means what it means to this pack.
pub(crate) fn closure(
    library: &mut Library,
    pack: usize,
    findings: &mut Vec<Finding>,
) -> Result<Closure, CompileError> {
    let own: Vec<ModuleId> = library.modules_of(pack).collect();
    let mut decided: BTreeMap<Arc<str>, Meaning> = own
        .iter()
        .map(|&id| (library.modules[id].parsed.name.clone(), Some(id)))
        .collect();
    let mut pending: BTreeSet<_> = own.iter().map(|&id| turn(library, pack, id)).collect();
    let mut found: HashMap<(usize, String), Found> = HashMap::new();
    let mut same_text = Vec::new();
    let mut absent = Vec::new();
    while let Some((.., writer)) = pending.pop_first() {
        for wanted in names_in(library, writer) {
            let found = look_up(library, &mut found, writer, &wanted)?.clone();
            let own = library.modules[writer].pack == pack;
            if found.meanings.is_empty() && own && wanted.imported {
                let reason = format!("no pack has the module {}", wanted.module);
                let kind = FindingKind::MissingImport;
                findings.push(finding(library, kind, writer, &wanted, reason));
            }
            absent.extend(found.absent.map(|module| (writer, wanted.clone(), module)));
            for (module, meaning) in &found.meanings {
                let used = match decided.get(module) {
                    Some(&used) => used,
                    None => {
                        let used = match is_base_module(module) {
                            true => related(library, pack, module)?,
                            false => *meaning,
                        };
                        pending.extend(used.map(|id| turn(library, pack, id)));
                        decided.insert(module.clone(), used);
                        used
                    }
                };
                if let Some(reason) = other_copy(library, module, used, *meaning) {
                    let kind = FindingKind::ImportFromOtherCopy;
                    findings.push(finding(library, kind, writer, &wanted, reason));
                    continue;
                }
                if found.foreign {
                    let reason = format!("the module was found {}", place(library, *meaning));
                    let kind = FindingKind::ImportFromOtherPack;
                    findings.push(finding(library, kind, writer, &wanted, reason));
                }
                same_text.extend(meaning.filter(|_| *meaning != used));
            }
        }
    }

    // The resolver looks for a symbol that the old module does not have in the new one, also
    // when only another vendor brought that.
    for (writer, wanted, module) in absent {
        if let Some(&Some(id)) = decided.get(&module) {
            let place = place(library, Some(id));
            let reason = format!("a symbol that is not in it is taken from {module} {place}");
            let kind = FindingKind::ImportFromOtherPack;
            findings.push(finding(library, kind, writer, &wanted, reason));
        }
    }

    // A copy with the text of the one that is used can still name other modules.
    let mut seen = HashSet::new();
    while let Some(copy) = same_text.pop() {
        if !seen.insert(copy) {
            continue;
        }
        for wanted in names_in(library, copy) {
            let found = look_up(library, &mut found, copy, &wanted)?;
            for (module, meaning) in &found.meanings {
                let Some(&used) = decided.get(module) else {
                    continue;
                };
                if let Some(reason) = other_copy(library, module, used, *meaning) {
                    let kind = FindingKind::ImportFromOtherCopy;
                    findings.push(finding(library, kind, copy, &wanted, reason));
                } else {
                    same_text.extend(meaning.filter(|_| *meaning != used));
                }
            }
        }
    }
    let modules = decided.into_iter();
    Ok(modules.filter_map(|(name, id)| Some((name, id?))).collect())
}

/// The place of a module in the order in which modules decide what names mean.
fn turn(library: &Library, own: usize, id: ModuleId) -> (u8, usize, Arc<str>, ModuleId) {
    let module = &library.modules[id];
    let class = match library.pack(module.pack).class {
        _ if module.pack == own => 0,
        PackClass::Standard => 1,
        PackClass::Operator | PackClass::Vendor => 2,
    };
    (class, module.pack, module.parsed.name.clone(), id)
}

fn names_in(library: &Library, writer: ModuleId) -> BTreeSet<Wanted> {
    let parsed = &library.modules[writer].parsed;
    let wanted = |imported| {
        move |name: &ModuleName| Wanted {
            module: name.module.clone(),
            line: name.line,
            imported,
        }
    };
    let imports = parsed.imports.iter().map(wanted(true));
    imports
        .chain(parsed.qualifiers.iter().map(wanted(false)))
        .collect()
}

fn look_up<'f>(
    library: &mut Library,
    found: &'f mut HashMap<(usize, String), Found>,
    writer: ModuleId,
    wanted: &Wanted,
) -> Result<&'f Found, CompileError> {
    let key = (library.modules[writer].pack, wanted.module.clone());
    if !found.contains_key(&key) {
        let result = find(library, key.0, &key.1)?;
        found.insert(key.clone(), result);
    }
    Ok(&found[&key])
}

/// The module with this name in the pack, or else in the standard modules.
fn related(library: &mut Library, pack: usize, name: &str) -> Result<Meaning, CompileError> {
    let packs = library.other_packs(pack);
    let standard = packs.filter(|(_, class)| *class == PackClass::Standard);
    let packs: Vec<usize> = [pack].into_iter().chain(standard.map(|it| it.0)).collect();
    for pack in packs {
        if let Some(module) = library.in_pack(pack, name)? {
            return Ok(Some(module));
        }
    }
    Ok(None)
}

/// An old name stands for itself and for the module that replaced it, symbol by symbol, so
/// both are looked up in the pack and in the standard modules. A module of an unrelated pack
/// counts only when neither is there.
fn find(library: &mut Library, pack: usize, name: &str) -> Result<Found, CompileError> {
    let names = [Some(name), base_module_import_alias(name)];
    let names: Vec<&str> = names.into_iter().flatten().collect();
    let mut meanings = Vec::new();
    for &name in &names {
        meanings.push((name.into(), related(library, pack, name)?));
    }
    if meanings.iter().any(|(_, meaning)| meaning.is_some())
        || names.iter().any(|name| is_base_module(name))
    {
        // Another pack still decides about the replacement when only the old module is here.
        let (meanings, absent): (Vec<(Arc<str>, _)>, Vec<_>) =
            meanings
                .into_iter()
                .partition(|(other, meaning): &(Arc<str>, Meaning)| {
                    meaning.is_some() || **other == *name || is_base_module(other)
                });
        return Ok(Found {
            meanings,
            absent: absent.into_iter().map(|(other, _)| other).next(),
            foreign: false,
        });
    }
    let others: Vec<_> = library
        .other_packs(pack)
        .filter(|(_, class)| *class != PackClass::Standard)
        .collect();
    for &wanted in &names {
        for &(other, _) in &others {
            if library.in_pack(other, wanted)?.is_none() {
                continue;
            }
            let mut meanings = Vec::new();
            for &name in &names {
                let meaning = library.in_pack(other, name)?;
                meanings.extend(meaning.map(|id| (name.into(), Some(id))));
            }
            return Ok(Found {
                meanings,
                absent: None,
                foreign: true,
            });
        }
    }
    Ok(Found::default())
}

/// Says so when a name has to mean another module than it should.
fn other_copy(library: &Library, name: &str, used: Meaning, meant: Meaning) -> Option<String> {
    let digest = |id: Meaning| id.map(|id| library.modules[id].parsed.digest);
    if digest(used) == digest(meant) {
        return None;
    }
    let place = |id: Meaning| match base_module_import_alias(name) {
        Some(alias) if id.is_none() => format!("in {alias}"),
        _ => place(library, id),
    };
    Some(format!(
        "the copy {} is used, not the one {}",
        place(used),
        place(meant)
    ))
}

fn place(library: &Library, id: Meaning) -> String {
    let Some(id) = id else {
        return "in the compiler".to_string();
    };
    let module = &library.modules[id];
    let file = &library.files[module.file].path;
    format!("in pack {}, file {file}", library.pack_name(module.pack))
}

fn finding(
    library: &Library,
    kind: FindingKind,
    writer: ModuleId,
    wanted: &Wanted,
    reason: String,
) -> Finding {
    let mut finding = library.finding(kind, writer, wanted.line);
    finding.name = wanted.module.as_str().into();
    finding.reason = reason;
    finding
}
