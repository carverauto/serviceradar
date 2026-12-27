//! What the steps of an OID mean.
//!
//! Every step gets one node, or none. A step depends on the step before it and, when it is
//! looked up by name, on one step of one definition. Nothing is tried a second time when that
//! fails, so the result does not depend on the order in which definitions are resolved.

use std::collections::{HashMap, HashSet};

use crate::ir::OidComponent;
use crate::types::ResolutionDomain;

use super::super::types::NodeId;
use super::context::{IrModuleId, ResolverContext};
use super::oids::OidDef;

/// Longest object identifier SNMP allows (RFC 3416, section 4.1).
pub(super) const MAX_OID_ARCS: usize = 128;

/// The roots of the tree by number. No module defines them, so they count as names of
/// SNMPv2-SMI.
pub(super) const ROOTS: [&str; 3] = ["ccitt", "iso", "joint-iso-ccitt"];

/// What a name inside an OID leads to.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Target {
    /// A number below the root of the tree.
    Root(u32),
    /// A definition, by its position among the definitions with an OID.
    Definition(usize),
    /// A step `name(number)` of a definition.
    Label { definition: usize, step: usize },
}

/// Why the OID of a definition ends early.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Failure {
    /// The definition has no steps.
    Empty,
    /// The next step has no node.
    Unknown,
    /// The next step leads back to the definition.
    Cycle,
    /// The last step is number 129.
    TooLong,
}

/// The nodes of the steps of one definition, as far as they are known.
#[derive(Default)]
pub(super) struct Steps {
    pub nodes: Vec<NodeId>,
    pub failure: Option<Failure>,
    /// Waits for a step of another definition.
    waiting: bool,
}

type ByName<T> = HashMap<IrModuleId, HashMap<String, T>>;

/// The names that modules use inside OIDs. It is read before any OID is resolved.
pub(super) struct Names {
    definitions: ByName<usize>,
    /// The first step in the text of a module that writes a label.
    labels: ByName<(usize, usize)>,
    /// Definitions without an OID assignment, such as SMIv1 traps.
    without_oid: HashMap<IrModuleId, HashSet<String>>,
    /// Symbols that a module imports, also when the import fails.
    imported: HashMap<IrModuleId, HashSet<String>>,
}

fn get<T: Copy>(names: &ByName<T>, module: IrModuleId, name: &str) -> Option<T> {
    names.get(&module)?.get(name).copied()
}

fn has(names: &HashMap<IrModuleId, HashSet<String>>, module: IrModuleId, name: &str) -> bool {
    names.get(&module).is_some_and(|names| names.contains(name))
}

/// SNMPv2-SMI and RFC1155-SMI.
fn standard_modules(ctx: &ResolverContext) -> impl Iterator<Item = IrModuleId> {
    let allowed =
        super::rules::constrained_foundation_modules(ResolutionDomain::Oid, ctx.strictness);
    let modules = [ctx.snmpv2_smi, ctx.rfc1155_smi].into_iter().flatten();
    modules.filter(move |_| !allowed.is_empty())
}

pub(super) fn components<'a>(ctx: &'a ResolverContext, od: &OidDef) -> &'a [OidComponent] {
    let definition = &ctx.modules[od.ir_mod.index()].definitions[od.def_idx];
    definition.oid().map_or(&[], |oid| &oid.components)
}

impl Names {
    pub fn new(ctx: &ResolverContext, oid_defs: &[OidDef]) -> Self {
        let mut names = Self {
            definitions: HashMap::new(),
            labels: HashMap::new(),
            without_oid: HashMap::new(),
            imported: HashMap::new(),
        };
        for (module, m) in ctx.all_modules() {
            let without_oid = m.definitions.iter();
            let without_oid = without_oid.filter(|def| def.oid().is_none() && !def.is_type());
            let without_oid = without_oid.map(|definition| definition.name().to_string());
            names.without_oid.insert(module, without_oid.collect());
            let imported = m.imports.iter().map(|import| import.symbol.clone());
            names.imported.insert(module, imported.collect());
        }
        for (position, od) in oid_defs.iter().enumerate() {
            let definition = &ctx.modules[od.ir_mod.index()].definitions[od.def_idx];
            if definition.oid().is_some() {
                let definitions = names.definitions.entry(od.ir_mod).or_default();
                definitions.insert(od.name().to_string(), position);
            }
        }
        // The labels of the standard modules are names for all modules. A first step of
        // theirs is a label only when none of their later steps has its name.
        let standard = |position: &usize| is_standard(ctx, oid_defs[*position].ir_mod);
        let (standard, others): (Vec<_>, Vec<_>) = (0..oid_defs.len()).partition(standard);
        for &position in &standard {
            names.add_labels(ctx, oid_defs, position, |step| step > 0);
        }
        for &position in &standard {
            names.add_labels(ctx, oid_defs, position, |step| step == 0);
        }
        for position in others {
            names.add_labels(ctx, oid_defs, position, |_| true);
        }
        names
    }

    fn add_labels(
        &mut self,
        ctx: &ResolverContext,
        oid_defs: &[OidDef],
        position: usize,
        wanted: impl Fn(usize) -> bool,
    ) {
        let od = &oid_defs[position];
        let own = &ctx.modules[od.ir_mod.index()].name;
        let steps = components(ctx, od).iter().enumerate();
        for (step, component) in steps.filter(|(step, _)| wanted(*step)) {
            let name = match component {
                OidComponent::NamedNumber { name, number, .. }
                    if step > 0 || self.root_by_number(ctx, od.ir_mod, name, *number).is_some() =>
                {
                    name
                }
                OidComponent::QualifiedNamedNumber { module, name, .. }
                    if step > 0 && module == own =>
                {
                    name
                }
                _ => continue,
            };
            let labels = self.labels.entry(od.ir_mod).or_default();
            if !labels.contains_key(name) {
                labels.insert(name.clone(), (position, step));
            }
        }
    }

    /// The definition that a module means with a name, its own or an imported one.
    fn definition(&self, ctx: &ResolverContext, module: IrModuleId, name: &str) -> Option<usize> {
        get(&self.definitions, module, name).or_else(|| {
            let source = ctx.module_imports.get(&module)?.get(name)?;
            get(&self.definitions, *source, name)
        })
    }

    /// The name of a root, or a definition or a label of SNMPv2-SMI or RFC1155-SMI. Old
    /// modules use these without an import. RFC1155-SMI has `org` and `dod` only as labels.
    fn standard(&self, ctx: &ResolverContext, name: &str) -> Option<Target> {
        if let Some(number) = ROOTS.iter().position(|root| *root == name) {
            return Some(Target::Root(number as u32));
        }
        let definition = |module| get(&self.definitions, module, name);
        let label = |module| self.label(module, name);
        let definition = standard_modules(ctx).find_map(definition);
        definition
            .map(Target::Definition)
            .or_else(|| standard_modules(ctx).find_map(label))
    }

    /// Whether the module itself says that a name is something other than a label: a
    /// definition without an OID, or an import that fails.
    fn is_reserved(&self, module: IrModuleId, name: &str) -> bool {
        has(&self.without_oid, module, name) || has(&self.imported, module, name)
    }

    /// The first of: a definition of the module, one that it imports, a standard name, and
    /// a label of the module.
    pub fn target(&self, ctx: &ResolverContext, module: IrModuleId, name: &str) -> Option<Target> {
        if let Some(position) = self.definition(ctx, module, name) {
            return Some(Target::Definition(position));
        }
        if let Some(target) = self.standard(ctx, name) {
            return Some(target);
        }
        self.label(module, name)
    }

    fn label(&self, module: IrModuleId, name: &str) -> Option<Target> {
        if self.is_reserved(module, name) {
            return None;
        }
        let (definition, step) = get(&self.labels, module, name)?;
        Some(Target::Label { definition, step })
    }

    /// The root that a first step `name(number)` means. Its name decides when it is a
    /// definition, an import or a standard name.
    pub fn root_by_number(
        &self,
        ctx: &ResolverContext,
        module: IrModuleId,
        name: &str,
        number: u32,
    ) -> Option<Target> {
        let is_standard_name = match self.standard(ctx, name) {
            // The first step of a standard module that this is about, or one like it.
            Some(Target::Label { step: 0, .. }) => !is_standard(ctx, module),
            target => target.is_some(),
        };
        let known = is_standard_name
            || self.definition(ctx, module, name).is_some()
            || self.is_reserved(module, name);
        (!known && (number as usize) < ROOTS.len()).then_some(Target::Root(number))
    }

    /// What `module.name` means: a definition or a label of that module.
    fn qualified(&self, ctx: &ResolverContext, module: &str, name: &str) -> Option<Target> {
        let mut versions = ctx.module_versions(module).into_iter();
        versions.find_map(|version| self.in_module(ctx, version, name))
    }

    fn in_module(&self, ctx: &ResolverContext, module: IrModuleId, name: &str) -> Option<Target> {
        if let Some(position) = get(&self.definitions, module, name) {
            return Some(Target::Definition(position));
        }
        if ctx.snmpv2_smi == Some(module)
            && let Some(number) = ROOTS.iter().position(|root| *root == name)
        {
            return Some(Target::Root(number as u32));
        }
        self.label(module, name)
    }

    /// Records the names of an OID that an old module name led to in the module that replaced
    /// it. Only a name that decides a node counts, up to the first step that has none. Of a
    /// superseded definition, that is what its last label needs.
    pub fn record_replaced(&self, ctx: &mut ResolverContext, od: &OidDef, steps: &Steps) {
        let components = components(ctx, od).to_vec();
        let is_label = |step: &usize| {
            let label = self.written_label(ctx, od.ir_mod, *step, &components[*step]);
            label.is_some()
        };
        // No step is looked up behind the one that makes an OID too long.
        let failed = usize::from(steps.failure != Some(Failure::TooLong));
        let mut used = components.len().min(steps.nodes.len() + failed);
        if od.is_superseded() {
            used = (0..used).rfind(is_label).unwrap_or(0);
        }
        for (step, component) in components[..used].iter().enumerate() {
            let (of, name, range) = match component {
                OidComponent::QualifiedName {
                    module,
                    name,
                    range,
                } => (module, name, *range),
                OidComponent::QualifiedNamedNumber {
                    module,
                    name,
                    range,
                    ..
                } if step == 0 => (module, name, *range),
                _ => continue,
            };
            let versions = ctx.module_versions(of).into_iter();
            let mut versions = versions.filter(|it| self.in_module(ctx, *it, name).is_some());
            let version = versions
                .next()
                .map(|it| ctx.modules[it.index()].name.clone());
            if let Some(version) = version.filter(|version| version != of) {
                ctx.record_replaced_symbol(od.ir_mod, [of, &version], name, range);
            }
        }
    }

    pub fn component(
        &self,
        ctx: &ResolverContext,
        module: IrModuleId,
        component: &OidComponent,
    ) -> Option<Target> {
        match component {
            OidComponent::Number { value, .. } => {
                ((*value as usize) < ROOTS.len()).then_some(Target::Root(*value))
            }
            OidComponent::Name { name, .. } => self.target(ctx, module, name),
            OidComponent::NamedNumber { name, number, .. } => self
                .root_by_number(ctx, module, name, *number)
                .or_else(|| self.target(ctx, module, name)),
            OidComponent::QualifiedName {
                module: of, name, ..
            }
            | OidComponent::QualifiedNamedNumber {
                module: of, name, ..
            } => self.qualified(ctx, of, name),
        }
    }

    /// Whether a label only names its node. The name of a definition says nothing about a
    /// label: the definition has its own OID, or none when it does not resolve.
    pub fn names_node(
        &self,
        ctx: &ResolverContext,
        module: IrModuleId,
        of_module: Option<&str>,
        name: &str,
    ) -> bool {
        let imported = ctx.module_imports.get(&module).and_then(|of| of.get(name));
        let versions = of_module.map_or_else(Vec::new, |of| ctx.module_versions(of));
        let modules = [&module].into_iter().chain(imported);
        let mut modules = modules.chain(&versions);
        !modules.any(|&module| self.defines(ctx, module, name))
    }

    /// Whether a module has a definition of a name, with or without an OID. The roots are
    /// names of SNMPv2-SMI.
    fn defines(&self, ctx: &ResolverContext, module: IrModuleId, name: &str) -> bool {
        get(&self.definitions, module, name).is_some()
            || has(&self.without_oid, module, name)
            || (ctx.snmpv2_smi == Some(module) && ROOTS.contains(&name))
    }

    /// Whether a module imports a name or writes it as a label, also when neither leads to a
    /// node.
    pub fn is_used(&self, module: IrModuleId, name: &str) -> bool {
        has(&self.imported, module, name) || get(&self.labels, module, name).is_some()
    }

    /// Whether definitions can use a label, those of the module that writes it or of the one
    /// that it is written with.
    fn can_use_label(
        &self,
        ctx: &ResolverContext,
        module: IrModuleId,
        of_module: Option<&str>,
        name: &str,
    ) -> bool {
        match of_module {
            Some(of_module) => self.qualified(ctx, of_module, name).is_some(),
            None => self.definition(ctx, module, name).is_some() || !self.is_reserved(module, name),
        }
    }

    /// The node that all modules give to each of `wanted`. There is none when one module
    /// writes the name for another node, for a step without a node, or as a label that its
    /// definitions cannot use.
    pub fn only_nodes(
        &self,
        ctx: &ResolverContext,
        oid_defs: &[OidDef],
        all: &[Steps],
        wanted: &HashSet<String>,
    ) -> HashMap<String, Option<NodeId>> {
        let mut nodes: HashMap<String, Option<NodeId>> = HashMap::new();
        let mut add = |name: &str, node: Option<NodeId>| {
            if let Some(known) = nodes.get_mut(name) {
                *known = known.filter(|known| Some(*known) == node);
            } else if wanted.contains(name) {
                nodes.insert(name.to_string(), node);
            }
        };
        for (od, steps) in oid_defs.iter().zip(all) {
            add(od.name(), steps.last());
            for (step, component) in components(ctx, od).iter().enumerate() {
                if let Some((of_module, label)) =
                    self.written_label(ctx, od.ir_mod, step, component)
                {
                    let usable = self.can_use_label(ctx, od.ir_mod, of_module, label.name);
                    add(label.name, steps.node(step).filter(|_| usable));
                }
            }
        }
        nodes
    }

    /// The label of a step when it names its node, with the module that it is written with
    /// when that is another one.
    pub fn naming_label<'a>(
        &self,
        ctx: &ResolverContext,
        module: IrModuleId,
        step: usize,
        component: &'a OidComponent,
    ) -> Option<(Option<&'a str>, WrittenLabel<'a>)> {
        let (of_module, label) = self.written_label(ctx, module, step, component)?;
        let names_node = self.names_node(ctx, module, of_module, label.name);
        let own = &ctx.modules[module.index()].name;
        names_node.then_some((of_module.filter(|of| of != own), label))
    }

    /// The label of a step, with the module that it is written with.
    fn written_label<'a>(
        &self,
        ctx: &ResolverContext,
        module: IrModuleId,
        step: usize,
        component: &'a OidComponent,
    ) -> Option<(Option<&'a str>, WrittenLabel<'a>)> {
        let (of_module, name, range) = match component {
            OidComponent::NamedNumber {
                name,
                number,
                name_range,
                ..
            } if step > 0 || self.root_by_number(ctx, module, name, *number).is_some() => {
                (None, name, name_range)
            }
            OidComponent::QualifiedNamedNumber {
                module: of,
                name,
                name_range,
                ..
            } if step > 0 => (Some(of.as_str()), name, name_range),
            _ => return None,
        };
        let range = *range;
        Some((of_module, WrittenLabel { name, range }))
    }
}

pub(super) struct WrittenLabel<'a> {
    pub name: &'a str,
    pub range: crate::source::SourceRange,
}

impl Steps {
    /// The node of the definition itself.
    pub fn last(&self) -> Option<NodeId> {
        self.nodes
            .last()
            .copied()
            .filter(|_| self.failure.is_none())
    }

    /// The node of a step. An OID that is too long ends with a step that does not count.
    pub fn node(&self, step: usize) -> Option<NodeId> {
        let known = self.nodes.len() - usize::from(self.failure == Some(Failure::TooLong));
        self.nodes[..known].get(step).copied()
    }
}

/// Finds the node of every step of every definition.
pub(super) fn resolve(ctx: &mut ResolverContext, names: &Names, oid_defs: &[OidDef]) -> Vec<Steps> {
    let all = oid_defs.iter().map(|od| Steps {
        failure: components(ctx, od).is_empty().then_some(Failure::Empty),
        ..Steps::default()
    });
    let mut resolver = StepResolver {
        names,
        oid_defs,
        all: all.collect(),
        standard: None,
    };
    let is_standard = |position: &usize| is_standard(ctx, oid_defs[*position].ir_mod);
    let standard: Vec<usize> = (0..oid_defs.len()).filter(is_standard).collect();
    for &position in &standard {
        resolver.resolve(ctx, position);
    }
    let known = |position: usize| (position, resolver.all[position].nodes.len());
    resolver.standard = Some(standard.into_iter().map(known).collect());
    for position in 0..oid_defs.len() {
        resolver.resolve(ctx, position);
    }
    resolver.all
}

fn is_standard(ctx: &ResolverContext, module: IrModuleId) -> bool {
    [ctx.snmpv2_smi, ctx.rfc1155_smi].contains(&Some(module))
}

struct StepResolver<'a> {
    names: &'a Names,
    oid_defs: &'a [OidDef],
    all: Vec<Steps>,
    /// How many steps of each standard definition have a node without the help of another
    /// module. `None` while these are resolved, and only these.
    standard: Option<HashMap<usize, usize>>,
}

enum Step {
    Node(NodeId),
    /// The step of a definition that has to be resolved first.
    Needs(usize, usize),
    Unknown,
}

impl StepResolver<'_> {
    /// Resolves a definition. Of the definitions it needs, only the steps that it needs are
    /// resolved, because their later steps may lead back here.
    fn resolve(&mut self, ctx: &mut ResolverContext, position: usize) {
        let last = components(ctx, &self.oid_defs[position]).len();
        let mut stack = vec![(position, last.saturating_sub(1))];
        while let Some(&(current, goal)) = stack.last() {
            let steps = &self.all[current];
            if steps.failure.is_some() || steps.nodes.len() > goal {
                self.all[current].waiting = false;
                stack.pop();
                continue;
            }
            self.all[current].waiting = true;
            match self.next_step(ctx, current) {
                Step::Node(node) => {
                    let too_long = ctx.mib.tree().oid_of(node).len() > MAX_OID_ARCS;
                    let steps = &mut self.all[current];
                    steps.nodes.push(node);
                    steps.failure = too_long.then_some(Failure::TooLong);
                }
                Step::Unknown => self.all[current].failure = Some(Failure::Unknown),
                Step::Needs(needed, _)
                    if self.standard.is_none()
                        && !is_standard(ctx, self.oid_defs[needed].ir_mod) =>
                {
                    // The other module may need the standard nodes, so all of these wait.
                    for (waiting, _) in stack.drain(..) {
                        self.all[waiting].waiting = false;
                    }
                }
                Step::Needs(needed, _) if self.all[needed].waiting => {
                    // Each definition from there on waits for the next one.
                    let start = stack.iter().position(|(waiting, _)| *waiting == needed);
                    for (member, _) in &stack[start.unwrap_or(0)..] {
                        self.all[*member].failure = Some(Failure::Cycle);
                    }
                }
                Step::Needs(needed, step) => stack.push((needed, step)),
            }
        }
    }

    fn next_step(&self, ctx: &mut ResolverContext, position: usize) -> Step {
        let od = &self.oid_defs[position];
        let step = self.all[position].nodes.len();
        let component = components(ctx, od)[step].clone();
        let parent = self.all[position].nodes.last().copied();
        if let Some(parent) = parent {
            // Below another step the number gives the node and the name is only a label.
            if let OidComponent::Number { value: number, .. }
            | OidComponent::NamedNumber { number, .. }
            | OidComponent::QualifiedNamedNumber { number, .. } = component
            {
                return Step::Node(ctx.mib.tree.get_or_create_child(parent, number));
            }
            if let OidComponent::Name { name, .. } = &component
                && let Some(node) = self.standard_child(ctx, parent, name)
            {
                return Step::Node(node);
            }
        }
        if let OidComponent::Name { name, .. } | OidComponent::NamedNumber { name, .. } = &component
            && get(&self.names.definitions, od.ir_mod, name).is_none()
            && self.names.definition(ctx, od.ir_mod, name).is_some()
        {
            ctx.mark_import_used(od.ir_mod, name);
        }
        let node = match self.names.component(ctx, od.ir_mod, &component) {
            None => return Step::Unknown,
            Some(Target::Root(number)) => {
                let root = ctx.mib.tree().root();
                ctx.mib.tree.get_or_create_child(root, number)
            }
            Some(Target::Definition(needed)) => {
                let last = components(ctx, &self.oid_defs[needed]).len().checked_sub(1);
                let Some(last) = last else {
                    return Step::Unknown;
                };
                match self.node_or_step(needed, last) {
                    Step::Node(node) => node,
                    other => return other,
                }
            }
            Some(Target::Label { definition, step }) => match self.node_or_step(definition, step) {
                Step::Node(node) => node,
                other => return other,
            },
        };
        if parent.is_none_or(|parent| is_below(ctx, parent, node)) {
            Step::Node(node)
        } else {
            Step::Unknown
        }
    }

    fn node_or_step(&self, definition: usize, step: usize) -> Step {
        let steps = &self.all[definition];
        match steps.node(step) {
            Some(node) => Step::Node(node),
            None if steps.failure.is_some() => Step::Unknown,
            None => Step::Needs(definition, step),
        }
    }

    /// `{ iso org dod internet private enterprises }` means the standard nodes, also in a
    /// module that uses one of these names for a node of its own.
    fn standard_child(&self, ctx: &ResolverContext, parent: NodeId, name: &str) -> Option<NodeId> {
        let standard = self.standard.as_ref()?;
        let (definition, step) = match self.names.standard(ctx, name)? {
            Target::Definition(definition) => {
                let steps = components(ctx, &self.oid_defs[definition]).len();
                (definition, steps.checked_sub(1)?)
            }
            Target::Label { definition, step } => (definition, step),
            Target::Root(_) => return None,
        };
        if step >= *standard.get(&definition)? {
            return None;
        }
        let node = self.all[definition].node(step)?;
        (ctx.mib.tree().get(node).parent() == Some(parent)).then_some(node)
    }
}

/// Whether a name at a later step names a node of the branch that the steps before it
/// lead to.
fn is_below(ctx: &ResolverContext, parent: NodeId, node: NodeId) -> bool {
    let tree = ctx.mib.tree();
    let (parent, node) = (tree.oid_of(parent), tree.oid_of(node));
    node.len() > parent.len() && node.iter().zip(parent.iter()).all(|(a, b)| a == b)
}
