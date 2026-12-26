//! Refuses long chains before the compile, which follows them recursively.

use crate::CompileError;
use crate::closure::Closure;
use crate::library::{Library, ModuleId};
use crate::limits::{MAX_IMPORT_CHAIN, MAX_TYPE_CHAIN};
use mib_rs::compile::base_module_import_alias;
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
        let base = base.map(|base| (defining(library, &links, base, id), base.as_str()));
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
    /// Imported symbols that the module does not define itself, with the module that the
    /// resolver reads each from. That module can pass the symbol on.
    symbols: HashMap<&'a str, ModuleId>,
}

impl<'a> Links<'a> {
    fn new(library: &'a Library, closure: &Closure, id: ModuleId) -> Self {
        let parsed = &library.modules[id].parsed;
        let mut symbols = HashMap::new();
        let mut seen = HashSet::new();
        for import in &parsed.imports {
            let symbol = import.symbol.as_str();
            if !seen.insert(symbol) || parsed.definitions.contains_key(symbol) {
                continue;
            }
            if let Some(module) = bound(library, closure, &import.module, symbol) {
                symbols.insert(symbol, module);
            }
        }
        let modules: HashSet<ModuleId> = symbols.values().copied().collect();
        let mut modules: Vec<ModuleId> = modules.into_iter().collect();
        modules.sort_unstable();
        Self { modules, symbols }
    }
}

/// The module that an import of `symbol` from `from` reads, in the order of the resolver:
/// the named module if it defines the symbol, then the module of an old name, then the
/// named module, which passes the symbol on.
fn bound(library: &Library, closure: &Closure, from: &str, symbol: &str) -> Option<ModuleId> {
    let defines = |id: &ModuleId| library.modules[*id].parsed.definitions.contains_key(symbol);
    let named = closure.get(from).copied();
    let renamed = base_module_import_alias(from).and_then(|alias| closure.get(alias).copied());
    named.filter(defines).or(renamed.filter(defines)).or(named)
}

/// The module that defines `symbol` for `own`, following modules that pass it on.
fn defining(
    library: &Library,
    links: &HashMap<ModuleId, Links>,
    symbol: &str,
    own: ModuleId,
) -> ModuleId {
    let mut at = own;
    let mut seen = HashSet::new();
    while let Some(&next) = links[&at].symbols.get(symbol) {
        let defines = library.modules[next]
            .parsed
            .definitions
            .contains_key(symbol);
        if defines || !seen.insert(next) {
            return next;
        }
        at = next;
    }
    own
}

/// The smallest node from which a chain of more than `max` nodes starts. Every member of
/// a circle counts, and then the longest chain after the circle, so the length of a node
/// does not depend on where the search started.
fn longer_than<N: Copy + Ord + Hash>(
    max: usize,
    starts: impl Iterator<Item = N>,
    next: impl Fn(N) -> Vec<N>,
) -> Option<N> {
    let mut starts: Vec<N> = starts.collect();
    starts.sort_unstable();
    let mut circles = Circles {
        next,
        order: HashMap::new(),
        low: HashMap::new(),
        open: Vec::new(),
        on_open: HashSet::new(),
        calls: Vec::new(),
        circle: HashMap::new(),
        lengths: Vec::new(),
    };
    let mut longest: Option<N> = None;
    for start in starts {
        if circles.order.contains_key(&start) {
            continue;
        }
        circles.visit(start);
        while let Some((node, following)) = circles.calls.last_mut() {
            let (node, following) = (*node, following.pop());
            if let Some(following) = following {
                match circles.order.get(&following) {
                    None => circles.visit(following),
                    Some(&order) if circles.on_open.contains(&following) => {
                        circles.lower(node, order);
                    }
                    Some(_) => {}
                }
                continue;
            }
            circles.calls.pop();
            if let Some(parent) = circles.calls.last().map(|(parent, _)| *parent) {
                let low = circles.low[&node];
                circles.lower(parent, low);
            }
            if circles.low[&node] == circles.order[&node]
                && let Some(smallest) = circles.close(node, max)
            {
                longest = Some(longest.map_or(smallest, |longest| longest.min(smallest)));
            }
        }
    }
    longest
}

/// Tarjan's algorithm without recursion. A circle is a strongly connected component.
struct Circles<N, F> {
    next: F,
    order: HashMap<N, usize>,
    low: HashMap<N, usize>,
    open: Vec<N>,
    on_open: HashSet<N>,
    calls: Vec<(N, Vec<N>)>,
    circle: HashMap<N, usize>,
    /// Chain length of every finished circle.
    lengths: Vec<usize>,
}

impl<N: Copy + Ord + Hash, F: Fn(N) -> Vec<N>> Circles<N, F> {
    fn visit(&mut self, node: N) {
        let order = self.order.len();
        self.order.insert(node, order);
        self.low.insert(node, order);
        self.open.push(node);
        self.on_open.insert(node);
        self.calls.push((node, (self.next)(node)));
    }

    fn lower(&mut self, node: N, to: usize) {
        let low = self.low.entry(node).or_insert(to);
        *low = (*low).min(to);
    }

    /// Finishes the circle of `node`. Returns its smallest member if it is too long.
    fn close(&mut self, node: N, max: usize) -> Option<N> {
        let mut members = Vec::new();
        while let Some(member) = self.open.pop() {
            self.on_open.remove(&member);
            members.push(member);
            if member == node {
                break;
            }
        }
        let id = self.lengths.len();
        for &member in &members {
            self.circle.insert(member, id);
        }
        let after = members
            .iter()
            .flat_map(|&member| (self.next)(member))
            .filter_map(|following| self.circle.get(&following).copied())
            .filter(|&circle| circle != id)
            .map(|circle| self.lengths[circle])
            .max();
        let length = members.len() + after.unwrap_or(0);
        self.lengths.push(length);
        (length > max).then(|| members.into_iter().min()).flatten()
    }
}
