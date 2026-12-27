//! Phase 4: OID resolution.
//!
//! Builds the OID trie from symbolic OID assignments across all modules.
//! What each step of an OID means is in [`oid_steps`](super::oid_steps). This file
//! collects the definitions, names the nodes, and derives the OIDs of TRAP-TYPEs from
//! their enterprise (RFC 3584).
//!
//! When multiple modules define the same OID, ownership is determined by
//! [`should_prefer_module`], which prefers base modules, then SMIv2 over
//! SMIv1, then newer timestamps.

use std::collections::HashSet;

use crate::graph;
use crate::ir;
use crate::lower::base_modules;
use crate::source::SourceRange;
use crate::types::{DiagCode, Kind};

use super::super::types::*;
use super::super::{ModuleIdentityData, ModuleIdentityKind, OidLabel};
use super::context::{IrModuleId, ResolverContext, UnresolvedReason};
use super::oid_steps::{self, Failure, MAX_OID_ARCS, Names, ROOTS, Steps, Target};
use super::util::{language_rank, normalize_timestamp};

/// An OID definition collected for resolution, linking an IR definition
/// to its module and graph symbol.
pub(super) struct OidDef {
    pub(super) ir_mod: IrModuleId,
    pub(super) def_idx: usize,
    symbol: graph::Symbol,
    kind: OidDefKind,
}

impl OidDef {
    pub(super) fn name(&self) -> &str {
        &self.symbol.name
    }

    /// Whether another definition of the module has the name instead. Only the labels count
    /// then.
    fn is_superseded(&self) -> bool {
        self.symbol.name.is_empty()
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum OidDefKind {
    ObjectType,
    ModuleIdentity,
    ObjectIdentity,
    Notification,
    ValueAssignment,
    ObjectGroup,
    NotificationGroup,
    ModuleCompliance,
    AgentCapabilities,
}

impl OidDefKind {
    fn to_node_kind(self) -> Kind {
        match self {
            OidDefKind::ObjectType => Kind::Scalar, // refined later
            OidDefKind::ModuleIdentity => Kind::ModuleIdentity,
            OidDefKind::ObjectIdentity => Kind::ObjectIdentity,
            OidDefKind::Notification => Kind::Notification,
            OidDefKind::ValueAssignment => Kind::Node,
            OidDefKind::ObjectGroup => Kind::Group,
            OidDefKind::NotificationGroup => Kind::Group,
            OidDefKind::ModuleCompliance => Kind::Compliance,
            OidDefKind::AgentCapabilities => Kind::Capability,
        }
    }
}

/// Phase 4: Build the OID trie from symbolic OID references.
///
/// Collects all definitions with OID assignments, finds the node of every step of their
/// OIDs, and then names the nodes. TRAP-TYPE definitions are handled separately because
/// their OIDs are derived from the ENTERPRISE value and trap number per RFC 3584.
/// Populates [`ResolverContext::module_symbol_to_node`]
/// and registers nodes in the [`Mib`](super::super::mib::Mib) tree.
pub(super) fn resolve_oids(ctx: &mut ResolverContext) {
    let (oid_defs, trap_defs) = collect_oid_definitions(ctx);

    let names = Names::new(ctx, &oid_defs);
    let all = oid_steps::resolve(ctx, &names, &oid_defs);

    name_roots(ctx);
    let mut labels = HashSet::new();
    for (position, (od, steps)) in oid_defs.iter().zip(&all).enumerate() {
        name_labels(ctx, &names, &mut labels, position, od, steps);
        if !od.is_superseded() || oid_steps::has_label(ctx, od) {
            names.record_replaced(ctx, od, steps);
        }
        if od.is_superseded() {
            continue;
        }
        match steps.last() {
            Some(node) => finalize_oid_definition(ctx, od, node),
            None => record_failure(ctx, &names, &all, od, steps),
        }
    }

    // Resolve TRAP-TYPE definitions separately.
    let enterprises = find_enterprises(ctx, &names, &oid_defs, &all, &trap_defs);
    resolve_trap_type_definitions(ctx, &trap_defs, &enterprises);
}

fn collect_oid_definitions(ctx: &mut ResolverContext) -> (Vec<OidDef>, Vec<OidDef>) {
    let mut oid_defs = Vec::new();
    let mut trap_defs = Vec::new();
    let mut notif_without_oid: Vec<(IrModuleId, SourceRange, String)> = Vec::new();
    let mut unreadable_traps: Vec<(IrModuleId, SourceRange, String)> = Vec::new();

    for (ir_id, m) in ctx.all_modules() {
        for (def_idx, def) in m.definitions.iter().enumerate() {
            match def {
                ir::Definition::ObjectType(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::ObjectType,
                    });
                }
                ir::Definition::ModuleIdentity(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::ModuleIdentity,
                    });
                }
                ir::Definition::ObjectIdentity(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::ObjectIdentity,
                    });
                }
                ir::Definition::Notification(d) => {
                    if d.trap_info.is_some() && d.oid.is_none() {
                        // TRAP-TYPE without OID - handle separately.
                        trap_defs.push(OidDef {
                            ir_mod: ir_id,
                            def_idx,
                            symbol: graph::Symbol {
                                module: m.name.clone(),
                                name: d.name.clone(),
                            },
                            kind: OidDefKind::Notification,
                        });
                    } else if d.oid.is_some() {
                        oid_defs.push(OidDef {
                            ir_mod: ir_id,
                            def_idx,
                            symbol: graph::Symbol {
                                module: m.name.clone(),
                                name: d.name.clone(),
                            },
                            kind: OidDefKind::Notification,
                        });
                    } else {
                        notif_without_oid.push((ir_id, d.range, d.name.clone()));
                    }
                }
                ir::Definition::ValueAssignment(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::ValueAssignment,
                    });
                }
                ir::Definition::ObjectGroup(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::ObjectGroup,
                    });
                }
                ir::Definition::NotificationGroup(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::NotificationGroup,
                    });
                }
                ir::Definition::ModuleCompliance(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::ModuleCompliance,
                    });
                }
                ir::Definition::AgentCapabilities(d) => {
                    oid_defs.push(OidDef {
                        ir_mod: ir_id,
                        def_idx,
                        symbol: graph::Symbol {
                            module: m.name.clone(),
                            name: d.name.clone(),
                        },
                        kind: OidDefKind::AgentCapabilities,
                    });
                }
                ir::Definition::Unreadable(d) if !d.is_type => {
                    unreadable_traps.push((ir_id, d.range, d.name.clone()));
                }
                ir::Definition::TypeDef(_) | ir::Definition::Unreadable(_) => {} // skip types
            }
        }
    }

    for (ir_id, range, name) in notif_without_oid {
        ctx.emit_diagnostic(
            crate::types::DiagCode::NotifNoOid,
            Some(ir_id),
            Some(range),
            format!("notification {:?} has no OID or trap info", name),
        );
    }
    for (ir_id, range, name) in unreadable_traps {
        let message = format!("unresolved OID: {name:?} is a trap that cannot be read");
        ctx.emit_diagnostic(DiagCode::OidOrphan, Some(ir_id), Some(range), message);
    }

    (oid_defs, trap_defs)
}

fn get_oid_assignment(m: &ir::Module, def_idx: usize) -> Option<&ir::OidAssignment> {
    m.definitions[def_idx].oid()
}

/// Names the roots of the tree as SNMPv2-SMI would, so that no label does.
fn name_roots(ctx: &mut ResolverContext) {
    let Some(smi) = ctx.snmpv2_smi else {
        return;
    };
    let module = ctx.module_to_resolved[&smi];
    for (number, name) in (0..).zip(ROOTS) {
        if defines_with_oid(ctx, smi, name) {
            continue;
        }
        let root = ctx.mib.tree().root();
        let node = ctx.mib.tree.get_or_create_child(root, number);
        ctx.mib.tree.set_name(node, name.to_string());
        ctx.mib.tree.set_module(node, module);
        ctx.mib.tree.set_kind(node, Kind::Node);
        ctx.mib.module_mut(module).add_node(name, node);
        ctx.mib.register_node(name, node);
        let symbols = ctx.module_symbol_to_node.entry(smi).or_default();
        symbols.insert(name.to_string(), node);
        ctx.mib.oid_labels.push(OidLabel {
            module,
            of_module: None,
            name: name.to_string(),
            node,
            range: None,
        });
    }
}

/// Gives nodes the names of the labels that lead to them, and records the labels. A node
/// keeps one name, so the record is the only place that has every label.
fn name_labels(
    ctx: &mut ResolverContext,
    names: &Names,
    recorded: &mut HashSet<(IrModuleId, Option<String>, NodeId, String)>,
    position: usize,
    od: &OidDef,
    steps: &Steps,
) {
    let components = oid_steps::components(ctx, od).to_vec();
    for (step, (component, &node)) in components.iter().zip(&steps.nodes).enumerate() {
        let Some((of_module, label)) = names.naming_label(ctx, od.ir_mod, step, component) else {
            continue;
        };
        let name = label.name;
        if names.target(ctx, od.ir_mod, name)
            == Some(Target::Label {
                definition: position,
                step,
            })
        {
            let symbols = ctx.module_symbol_to_node.entry(od.ir_mod).or_default();
            symbols.insert(name.to_string(), node);
        }
        let of_module = of_module.map(str::to_string);
        if recorded.insert((od.ir_mod, of_module.clone(), node, name.to_string())) {
            ctx.mib.oid_labels.push(OidLabel {
                module: ctx.module_to_resolved[&od.ir_mod],
                of_module: of_module.clone(),
                name: name.to_string(),
                node,
                range: Some(label.range),
            });
        }
        // The name of another module says nothing about the names of this one.
        if of_module.is_some() {
            continue;
        }
        if step + 1 < components.len() {
            set_intermediate_node(ctx, od, node, name);
        } else if ctx.mib.tree().get(node).name.is_empty() {
            ctx.mib.tree.set_name(node, name.to_string());
        }
    }
}

/// The node that a name inside an OID leads to.
fn node_of(ctx: &mut ResolverContext, all: &[Steps], target: Target) -> Option<NodeId> {
    match target {
        Target::Root(number) => {
            let root = ctx.mib.tree().root();
            Some(ctx.mib.tree.get_or_create_child(root, number))
        }
        Target::Definition(position) => all[position].last(),
        Target::Label { definition, step } => all[definition].node(step),
    }
}

/// Why a step of an OID has no node.
fn why_unknown(
    ctx: &mut ResolverContext,
    names: &Names,
    all: &[Steps],
    module: IrModuleId,
    component: &ir::OidComponent,
) -> UnresolvedReason {
    if let Some(target) = names.component(ctx, module, component) {
        return match node_of(ctx, all, target) {
            Some(_) => UnresolvedReason::ParentElsewhere,
            None => UnresolvedReason::ParentWithoutOid,
        };
    }
    let (of_module, name) = match component {
        ir::OidComponent::Number { .. } => return UnresolvedReason::ComponentNotFound,
        ir::OidComponent::Name { name, .. } | ir::OidComponent::NamedNumber { name, .. } => {
            (None, name)
        }
        ir::OidComponent::QualifiedName { module, name, .. }
        | ir::OidComponent::QualifiedNamedNumber { module, name, .. } => {
            (Some(module.as_str()), name)
        }
    };
    // What defines the name without giving it an OID is a trap.
    if names.names_node(ctx, module, of_module, name) {
        UnresolvedReason::ComponentNotFound
    } else {
        UnresolvedReason::ParentWithoutOid
    }
}

/// Reports why a definition has no OID.
fn record_failure(
    ctx: &mut ResolverContext,
    names: &Names,
    all: &[Steps],
    od: &OidDef,
    steps: &Steps,
) {
    let components = oid_steps::components(ctx, od).to_vec();
    let (reason, component) = match steps.failure {
        Some(Failure::Unknown) => {
            let step = steps.nodes.len();
            let reason = why_unknown(ctx, names, all, od.ir_mod, &components[step]);
            (reason, step)
        }
        Some(Failure::Cycle) => (UnresolvedReason::DependencyCycle, steps.nodes.len()),
        Some(Failure::TooLong) => {
            let range = components[steps.nodes.len() - 1].range();
            ctx.emit_diagnostic(
                DiagCode::OidOrphan,
                Some(od.ir_mod),
                Some(range),
                format!(
                    "unresolved OID: {:?} has more than {MAX_OID_ARCS} numbers",
                    od.name()
                ),
            );
            return;
        }
        Some(Failure::Empty) => {
            let range = ctx.modules[od.ir_mod.index()].definitions[od.def_idx].range();
            ctx.emit_diagnostic(
                DiagCode::OidOrphan,
                Some(od.ir_mod),
                Some(range),
                format!("unresolved OID: {:?} has no numbers", od.name()),
            );
            return;
        }
        None => return,
    };
    let component = &components[component];
    let name = match component {
        ir::OidComponent::Name { name, .. } | ir::OidComponent::NamedNumber { name, .. } => {
            name.clone()
        }
        ir::OidComponent::QualifiedName { module, name, .. }
        | ir::OidComponent::QualifiedNamedNumber { module, name, .. } => format!("{module}.{name}"),
        ir::OidComponent::Number { value, .. } => value.to_string(),
    };
    let range = component.range();
    let module = ctx.modules[od.ir_mod.index()].name.clone();
    ctx.record_unresolved_oid(od.name(), name, module, reason, od.ir_mod, range);
}

/// Whether the module has a definition of `name` with an OID, also one whose OID does
/// not resolve.
fn defines_with_oid(ctx: &ResolverContext, ir_mod: IrModuleId, name: &str) -> bool {
    ctx.module_oid_def_names
        .get(&ir_mod)
        .is_some_and(|names| names.contains(name))
}

/// Set name and module for an intermediate (non-leaf) OID path component,
/// gated behind should_prefer_module so that path-declaring vendor modules
/// don't overwrite ownership of well-known OIDs.
fn set_intermediate_node(ctx: &mut ResolverContext, od: &OidDef, child: NodeId, name: &str) {
    let existing_mod = ctx.mib.tree().get(child).module;
    let existing_name = ctx.mib.tree().get(child).name.clone();

    let prefer = existing_mod.is_none() || should_prefer_module(ctx, existing_mod, od.ir_mod);
    if prefer || existing_name.is_empty() {
        ctx.mib.tree.set_name(child, name.to_string());
    }
    if prefer && let Some(&resolved_mod) = ctx.module_to_resolved.get(&od.ir_mod) {
        ctx.mib.tree.set_module(child, resolved_mod);
    }
    ctx.mib.register_node(name, child);
    if ctx.mib.tree().get(child).kind == Kind::Internal {
        ctx.mib.tree.set_kind(child, Kind::Node);
    }
}

fn finalize_oid_definition(ctx: &mut ResolverContext, od: &OidDef, node_id: NodeId) {
    let (def_range, oid_definition_text, oid_definition_status) = {
        let m = &ctx.modules[od.ir_mod.index()];
        let def = &m.definitions[od.def_idx];
        let def_range = def.range();
        let (oid_definition_text, oid_definition_status) = match def {
            ir::Definition::ValueAssignment(va) => {
                (Some((va.description.clone(), va.reference.clone())), None)
            }
            ir::Definition::ObjectIdentity(oi) => (
                Some((oi.description.clone(), oi.reference.clone())),
                Some(oi.status),
            ),
            // MODULE-IDENTITY description is stored on module metadata, not on the
            // node. Populating it here would break parity with gomib, which also
            // does not set it on the node. Both repos should be updated together
            // if this changes.
            _ => (None, None),
        };
        (def_range, oid_definition_text, oid_definition_status)
    };
    let resolved_mod_id = ctx.module_to_resolved[&od.ir_mod];

    if let Some(identity) = declared_identity(ctx, od, node_id) {
        ctx.mib.module_mut(resolved_mod_id).add_identity(identity);
    }

    // Detect OID reuse/registration conflicts before overwriting the node label.
    let existing_name = ctx.mib.tree().get(node_id).name.clone();
    if !existing_name.is_empty() && existing_name != od.name() {
        let code = if is_registered_kind(ctx.mib.tree().get(node_id).kind) {
            crate::types::DiagCode::OidRegistered
        } else {
            crate::types::DiagCode::OidReuse
        };
        let msg = if code == crate::types::DiagCode::OidRegistered {
            format!(
                "{:?}: registers OID already registered by {:?}",
                od.name(),
                existing_name
            )
        } else {
            format!(
                "{:?}: reuses OID assigned to {:?}",
                od.name(),
                existing_name
            )
        };
        ctx.emit_diagnostic(code, Some(od.ir_mod), Some(def_range), msg);
    }

    // RFC 2578 section 7.10: for administrative assignments the last
    // sub-identifier must not be zero (except zeroDotZero).
    if !matches!(
        od.kind,
        OidDefKind::ModuleIdentity | OidDefKind::ObjectIdentity | OidDefKind::ValueAssignment
    ) {
        let oid = ctx.mib.tree().oid_of(node_id);
        if !oid.is_empty() && oid[oid.len() - 1] == 0 && (oid.len() != 2 || oid[0] != 0) {
            ctx.emit_diagnostic(
                crate::types::DiagCode::LastSubidZero,
                Some(od.ir_mod),
                Some(def_range),
                format!("{:?}: last sub-identifier must not be zero", od.name()),
            );
        }
    }

    // The node's kind, name, range, description, and module all reflect the
    // preferred module. Gate all of them behind the same preference check
    // so they stay in sync.
    let existing_mod = ctx.mib.tree().get(node_id).module;
    let prefer = existing_mod.is_none() || should_prefer_module(ctx, existing_mod, od.ir_mod);

    if prefer {
        ctx.mib.tree.set_name(node_id, od.name().to_string());

        let node_kind = od.kind.to_node_kind();
        ctx.mib.tree.set_kind(node_id, node_kind);

        ctx.mib.tree.set_range(node_id, Some(def_range));

        if let Some((description, reference)) = oid_definition_text {
            if !description.is_empty() {
                ctx.mib.tree.set_description(node_id, description);
            }
            if !reference.is_empty() {
                ctx.mib.tree.set_reference(node_id, reference);
            }
        }

        if let Some(status) = oid_definition_status {
            ctx.mib.tree.set_status(node_id, status);
        }

        ctx.mib.tree.set_module(node_id, resolved_mod_id);
        if od.kind == OidDefKind::ModuleIdentity {
            let oid = ctx.mib.tree().oid_of(node_id).clone();
            ctx.mib.module_mut(resolved_mod_id).oid = Some(oid);
        }
    } else if existing_name.is_empty() {
        // No prior name - set name even if module isn't preferred, so the
        // node isn't left unnamed.
        ctx.mib.tree.set_name(node_id, od.name().to_string());
    }

    // Register symbol -> node mapping.
    ctx.module_symbol_to_node
        .entry(od.ir_mod)
        .or_default()
        .insert(od.name().to_string(), node_id);

    // Register in Mib name index.
    ctx.mib.register_node(od.name(), node_id);

    // Non-semantic definitions get added to module's node list now.
    // Semantic definitions (ObjectType, Notification, etc.) are deferred to semantics phase.
    match od.kind {
        OidDefKind::ValueAssignment | OidDefKind::ObjectIdentity | OidDefKind::ModuleIdentity => {
            ctx.mib
                .module_mut(resolved_mod_id)
                .add_node(od.name(), node_id);
        }
        _ => {} // deferred to semantics
    }
}

fn declared_identity(
    ctx: &ResolverContext,
    od: &OidDef,
    node_id: NodeId,
) -> Option<ModuleIdentityData> {
    let definition = &ctx.modules[od.ir_mod.index()].definitions[od.def_idx];
    let oid = ctx.mib.tree().oid_of(node_id).clone();
    let oid_refs = get_oid_assignment(&ctx.modules[od.ir_mod.index()], od.def_idx)
        .map(|assignment| ctx.build_oid_refs(od.ir_mod, assignment))
        .unwrap_or_default();
    let empty = String::new;

    let identity = match definition {
        ir::Definition::ModuleIdentity(item) => ModuleIdentityData {
            name: item.name.clone(),
            kind: ModuleIdentityKind::ModuleIdentity,
            oid,
            status: None,
            description: item.description.clone(),
            reference: empty(),
            last_updated: item.last_updated.clone(),
            organization: item.organization.clone(),
            contact_info: item.contact_info.clone(),
            revisions: item
                .revisions
                .iter()
                .map(|revision| Revision {
                    date: revision.date.clone(),
                    description: revision.description.clone(),
                    range: revision.range,
                })
                .collect(),
            oid_refs,
            range: item.range,
        },
        ir::Definition::ObjectIdentity(item) => ModuleIdentityData {
            name: item.name.clone(),
            kind: ModuleIdentityKind::ObjectIdentity,
            oid,
            status: Some(item.status),
            description: item.description.clone(),
            reference: item.reference.clone(),
            last_updated: empty(),
            organization: empty(),
            contact_info: empty(),
            revisions: Vec::new(),
            oid_refs,
            range: item.range,
        },
        ir::Definition::ValueAssignment(item) => ModuleIdentityData {
            name: item.name.clone(),
            kind: ModuleIdentityKind::ObjectIdentifier,
            oid,
            status: None,
            description: item.description.clone(),
            reference: item.reference.clone(),
            last_updated: empty(),
            organization: empty(),
            contact_info: empty(),
            revisions: Vec::new(),
            oid_refs,
            range: item.range,
        },
        _ => return None,
    };
    Some(identity)
}

fn finalize_trap_type_definition(ctx: &mut ResolverContext, od: &OidDef, node_id: NodeId) {
    let resolved_mod_id = ctx.module_to_resolved[&od.ir_mod];
    let existing_mod = ctx.mib.tree().get(node_id).module;
    let prefer = existing_mod.is_none() || should_prefer_module(ctx, existing_mod, od.ir_mod);

    if prefer {
        ctx.mib.tree.set_name(node_id, od.name().to_string());
        ctx.mib.tree.set_kind(node_id, Kind::Notification);
        ctx.mib.tree.set_module(node_id, resolved_mod_id);
    } else if ctx.mib.tree().get(node_id).name.is_empty() {
        ctx.mib.tree.set_name(node_id, od.name().to_string());
    }

    ctx.trap_nodes.insert((od.ir_mod, od.def_idx), node_id);
    if !defines_with_oid(ctx, od.ir_mod, od.name()) {
        ctx.module_symbol_to_node
            .entry(od.ir_mod)
            .or_default()
            .entry(od.name().to_string())
            .or_insert(node_id);
    }
    ctx.mib.register_node(od.name(), node_id);
}

fn is_registered_kind(kind: Kind) -> bool {
    matches!(
        kind,
        Kind::Scalar
            | Kind::Table
            | Kind::Row
            | Kind::Column
            | Kind::Notification
            | Kind::Group
            | Kind::Compliance
            | Kind::Capability
    )
}

fn enterprise_of<'a>(ctx: &'a ResolverContext, od: &OidDef) -> Option<&'a str> {
    match &ctx.modules[od.ir_mod.index()].definitions[od.def_idx] {
        ir::Definition::Notification(trap) => Some(&trap.trap_info.as_ref()?.enterprise),
        _ => None,
    }
}

/// Finds the node of each trap's enterprise. A trap is never the enterprise of another trap,
/// so a trap with the name of its enterprise does not hide it. A name that the module neither
/// defines nor imports nor writes as a label may be the one node that other modules give
/// that name.
fn find_enterprises(
    ctx: &mut ResolverContext,
    names: &Names,
    oid_defs: &[OidDef],
    steps: &[Steps],
    trap_defs: &[OidDef],
) -> Vec<Result<NodeId, UnresolvedReason>> {
    let targets = trap_defs.iter().map(|od| {
        let name = enterprise_of(ctx, od)?;
        names.target(ctx, od.ir_mod, name)
    });
    let targets: Vec<Option<Target>> = targets.collect();
    let mut wanted = HashSet::new();
    if super::rules::allows_trap_enterprise_fallback(ctx.strictness) {
        let unknown = trap_defs.iter().zip(&targets);
        let unknown = unknown.filter(|(_, target)| target.is_none());
        let unknown = unknown.filter_map(|(od, _)| Some((od.ir_mod, enterprise_of(ctx, od)?)));
        let unknown = unknown.filter(|(module, name)| !names.is_used(*module, name));
        wanted.extend(unknown.map(|(_, name)| name.to_string()));
    }
    let elsewhere = names.only_nodes(ctx, oid_defs, steps, &wanted);
    let mut enterprises = Vec::with_capacity(trap_defs.len());
    for (od, target) in trap_defs.iter().zip(targets) {
        let name = enterprise_of(ctx, od).unwrap_or_default().to_string();
        if let Some(Target::Definition(_)) = target
            && !defines_with_oid(ctx, od.ir_mod, &name)
        {
            ctx.mark_import_used(od.ir_mod, &name);
        }
        enterprises.push(match target {
            None if names.is_used(od.ir_mod, &name) => Err(UnresolvedReason::ComponentNotFound),
            None => {
                let node = elsewhere.get(&name).copied().flatten();
                node.ok_or(UnresolvedReason::ComponentNotFound)
            }
            Some(target) => node_of(ctx, steps, target).ok_or(UnresolvedReason::ParentWithoutOid),
        });
    }
    enterprises
}

/// Resolve TRAP-TYPE definitions (OID derived from enterprise + trap number).
fn resolve_trap_type_definitions(
    ctx: &mut ResolverContext,
    trap_defs: &[OidDef],
    enterprises: &[Result<NodeId, UnresolvedReason>],
) {
    // snmpTraps OID: 1.3.6.1.6.3.1.1.5
    let snmp_traps_oid = [1u32, 3, 6, 1, 6, 3, 1, 1, 5];
    // RFC 1215 defines the generic traps 0 to 5 with the enterprise snmp. Other numbers are
    // specific to the enterprise, also below snmpTraps.
    let snmp_oid = [1u32, 3, 6, 1, 2, 1, 11];

    for (od, &enterprise_node) in trap_defs.iter().zip(enterprises) {
        // Extract data from IR before mutable operations.
        let (enterprise_name, trap_number, range) = {
            let m = &ctx.modules[od.ir_mod.index()];
            let def = &m.definitions[od.def_idx];
            let notif = match def {
                ir::Definition::Notification(n) => n,
                _ => continue,
            };
            let trap_info = match &notif.trap_info {
                Some(ti) => ti,
                None => continue,
            };
            (
                trap_info.enterprise.clone(),
                trap_info.trap_number,
                notif.range,
            )
        };

        let enterprise_node = match enterprise_node {
            Ok(n) => n,
            Err(reason) => {
                let mod_name = ctx.modules[od.ir_mod.index()].name.clone();
                ctx.record_unresolved_oid(
                    od.name(),
                    &enterprise_name,
                    &mod_name,
                    reason,
                    od.ir_mod,
                    range,
                );
                continue;
            }
        };

        // Determine OID based on RFC 3584 rules.
        let enterprise_oid = ctx.mib.tree().oid_of(enterprise_node).clone();
        if enterprise_oid.len() + 2 > MAX_OID_ARCS {
            ctx.emit_diagnostic(
                DiagCode::OidOrphan,
                Some(od.ir_mod),
                Some(range),
                format!(
                    "unresolved OID: {:?} has more than {MAX_OID_ARCS} numbers",
                    od.name()
                ),
            );
            continue;
        }
        let trap_node = if trap_number <= 5 && enterprise_oid.iter().eq(snmp_traps_oid.iter()) {
            // Generic trap: snmpTraps.(trapNumber+1)
            ctx.mib
                .tree
                .get_or_create_child(enterprise_node, trap_number + 1)
        } else if trap_number <= 5 && enterprise_oid.iter().eq(snmp_oid.iter()) {
            let mut node = ctx.mib.tree.root();
            for arc in snmp_traps_oid.into_iter().chain([trap_number + 1]) {
                node = ctx.mib.tree.get_or_create_child(node, arc);
            }
            node
        } else {
            // Enterprise-specific: enterprise.0.trapNumber
            let zero = ctx.mib.tree.get_or_create_child(enterprise_node, 0);
            ctx.mib.tree.get_or_create_child(zero, trap_number)
        };

        finalize_trap_type_definition(ctx, od, trap_node);
    }
}

/// Determine whether a new IR module should take ownership of a node over
/// the current owner.
///
/// Preference order:
/// - Base modules always win over user modules.
/// - SMIv2 is preferred over SMIv1 (higher [`language_rank`](super::util::language_rank)).
/// - Newer LAST-UPDATED timestamp wins among same-version modules.
/// - Lexicographic module name is used as a deterministic tiebreaker.
pub(super) fn should_prefer_module(
    ctx: &ResolverContext,
    current_resolved: Option<ModuleId>,
    new_ir: IrModuleId,
) -> bool {
    let current_resolved = match current_resolved {
        None => return true,
        Some(m) => m,
    };
    let current_ir = match ctx.resolved_to_module.get(&current_resolved) {
        None => return true,
        Some(&m) => m,
    };

    // Base modules always win. They are the authoritative source for
    // well-known OIDs (iso, org, dod, internet, etc.).
    let new_is_base = base_modules::is_base_module(&ctx.modules[new_ir.index()].name);
    let current_is_base = base_modules::is_base_module(&ctx.modules[current_ir.index()].name);
    if new_is_base != current_is_base {
        return new_is_base;
    }

    let new_rank = language_rank(ctx.module_language(new_ir));
    let current_rank = language_rank(ctx.module_language(current_ir));

    if new_rank != current_rank {
        return new_rank > current_rank;
    }

    // Same language rank - use LAST-UPDATED as tiebreaker (newer wins).
    let new_ts = normalize_timestamp(&ctx.extract_last_updated(new_ir));
    let current_ts = normalize_timestamp(&ctx.extract_last_updated(current_ir));
    if new_ts != current_ts {
        return new_ts > current_ts;
    }

    // Deterministic fallback: lexicographic module name for stable results
    // across implementations. No semantic basis, but reproducible.
    let new_name = &ctx.modules[new_ir.index()].name;
    let current_name = &ctx.modules[current_ir.index()].name;
    new_name < current_name
}
