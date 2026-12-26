//! Refuses long chains before the compile, which follows them recursively.

use crate::CompileError;
use crate::closure::{Closure, imported};
use crate::library::{Library, ModuleId};
use crate::limits::{MAX_IMPORT_CHAIN, MAX_TYPE_CHAIN};
use std::collections::{HashMap, HashSet};
use std::hash::Hash;

pub(crate) fn check(library: &Library, closure: &Closure) -> Result<(), CompileError> {
    let links: HashMap<ModuleId, Links> = closure
        .values()
        .map(|&id| (id, Links::new(library, closure, id)))
        .collect();

    let refuse = |limit, max, id: ModuleId| {
        let module = &library.modules[id];
        let file = &library.files[module.file].path;
        let place = format!("{file}, module {}", module.parsed.name);
        Err(CompileError::limit(limit, max, place))
    };

    let modules = closure.values().copied();
    if let Some(id) = longer_than(MAX_IMPORT_CHAIN, modules, |id| links[&id].modules.clone()) {
        return refuse("import chain length", MAX_IMPORT_CHAIN, id);
    }

    // A symbol can be passed on along a path that the check above does not take, because
    // modules may import from each other in a circle.
    let symbols = links
        .iter()
        .flat_map(|(id, links)| links.symbols.keys().map(|symbol| (*id, *symbol)));
    let long = longer_than(MAX_IMPORT_CHAIN, symbols, |(id, symbol)| {
        let next = links[&id].symbols.get(symbol);
        next.map(|next| (*next, symbol)).into_iter().collect()
    });
    if let Some((id, _)) = long {
        return refuse("import chain length", MAX_IMPORT_CHAIN, id);
    }

    let types = closure.values().flat_map(|&id| {
        let bases = &library.modules[id].parsed.type_bases;
        bases.keys().map(move |name| (id, name.as_str()))
    });
    let long = longer_than(MAX_TYPE_CHAIN, types, |(id, name)| {
        let base = library.modules[id].parsed.type_bases.get(name);
        let base = base.map(|base| (links[&id].defining(base, id), base.as_str()));
        base.into_iter().collect()
    });
    if let Some((id, _)) = long {
        return refuse("type chain length", MAX_TYPE_CHAIN, id);
    }
    Ok(())
}

/// Where the imports of one module lead.
struct Links<'a> {
    modules: Vec<ModuleId>,
    /// Imported symbols that the module does not define itself.
    symbols: HashMap<&'a str, ModuleId>,
}

impl<'a> Links<'a> {
    fn new(library: &'a Library, closure: &Closure, id: ModuleId) -> Self {
        let parsed = &library.modules[id].parsed;
        let found = parsed.imports.iter().filter_map(|import| {
            let module = imported(closure, &import.module)?;
            Some((import.symbol.as_str(), module))
        });
        let symbols: HashMap<_, _> = found
            .filter(|(symbol, _)| !parsed.definitions.contains_key(*symbol))
            .collect();
        let modules: HashSet<ModuleId> = symbols.values().copied().collect();
        let mut modules: Vec<ModuleId> = modules.into_iter().collect();
        modules.sort_unstable();
        Self { modules, symbols }
    }

    fn defining(&self, symbol: &str, own: ModuleId) -> ModuleId {
        self.symbols.get(symbol).copied().unwrap_or(own)
    }
}

/// A node from which a chain of more than `max` nodes starts. A link back to a node of the
/// same chain is a circle and ends it.
fn longer_than<N: Copy + Eq + Hash>(
    max: usize,
    starts: impl Iterator<Item = N>,
    next: impl Fn(N) -> Vec<N>,
) -> Option<N> {
    // Chain length of finished nodes. A node of the current chain has 0.
    let mut lengths: HashMap<N, usize> = HashMap::new();
    for start in starts {
        let mut stack = vec![(start, None::<Vec<N>>)];
        while let Some((node, open)) = stack.last_mut() {
            let node = *node;
            let open = match open {
                Some(open) => open,
                None if lengths.contains_key(&node) => {
                    stack.pop();
                    continue;
                }
                None => {
                    lengths.insert(node, 0);
                    open.insert(next(node))
                }
            };
            if let Some(following) = open.pop() {
                stack.push((following, None));
                continue;
            }
            stack.pop();
            let after = next(node);
            let longest = after.iter().filter_map(|next| lengths.get(next)).max();
            let length = 1 + longest.copied().unwrap_or(0);
            if length > max {
                return Some(node);
            }
            lengths.insert(node, length);
        }
    }
    None
}
