//! Native ownership of imported rows, immutable worlds, and bounded publication pages.
//! Rates and health never enter this model. Interface bindings survive cold reloads.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::sync::Arc;

use dgraph_topology::{CanonicalEdge, EgressClaim, EgressTopologyResult, TopologyView};
use rustler::NifMap;
use serviceradar_topology_atlas::{
    reconcile, reconcile_layer, BaseEdge, Cell, Device, Position, Relation, TopologyClass, World,
    ALGORITHM, WORLD_EXTENT,
};
use sha2::{Digest, Sha256};

use crate::bindings::{decode_colon_hex_ascii, is_mac, Binding, Bindings, Side};

pub const PAGE_LIMIT: usize = 500;
pub type Result<T> = std::result::Result<T, String>;

#[derive(Clone, Debug, PartialEq, Eq, NifMap)]
pub struct PositionRow {
    pub device_id: String,
    pub label: String,
    pub x: u32,
    pub y: u32,
    pub min_zoom: u8,
    pub parent_id: Option<String>,
    pub component_id: String,
    pub component_z: u8,
    pub component_x: u32,
    pub component_y: u32,
    pub placement_depth: u8,
    pub active: bool,
}

impl PositionRow {
    fn same_placement(&self, other: &Self) -> bool {
        self.x == other.x
            && self.y == other.y
            && self.parent_id == other.parent_id
            && self.component_id == other.component_id
            && self.component_z == other.component_z
            && self.component_x == other.component_x
            && self.component_y == other.component_y
            && self.placement_depth == other.placement_depth
    }

    pub fn position(&self) -> Position {
        Position {
            id: self.device_id.clone(),
            label: self.label.clone(),
            x: self.x,
            y: self.y,
            min_zoom: self.min_zoom,
            parent_id: self.parent_id.clone(),
            component_id: self.component_id.clone(),
            component: Cell {
                z: self.component_z,
                x: self.component_x,
                y: self.component_y,
            },
            placement_depth: self.placement_depth,
        }
    }

    pub fn from_position(p: Position, active: bool) -> Self {
        Self {
            device_id: p.id,
            label: p.label,
            x: p.x,
            y: p.y,
            min_zoom: p.min_zoom,
            parent_id: p.parent_id,
            component_id: p.component_id,
            component_z: p.component.z,
            component_x: p.component.x,
            component_y: p.component.y,
            placement_depth: p.placement_depth,
            active,
        }
    }

    fn validate(&self) -> Result<()> {
        let cell = Cell::new(self.component_z, self.component_x, self.component_y)
            .map_err(|_| "invalid position component")?;
        if self.device_id.is_empty()
            || self.label.len() > 256
            || self.component_id.is_empty()
            || self.min_zoom > 24
            || self.component_z > 12
            || u16::from(self.component_z) + u16::from(self.placement_depth) > 24
            || !cell.contains(self.x, self.y)
        {
            return Err("invalid persisted position".into());
        }
        Ok(())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, NifMap)]
pub struct RelationRow {
    pub relation_id: String,
    pub source_id: String,
    pub target_id: String,
    pub evidence_class: Option<String>,
    pub role: Option<String>,
    pub source_if_index: Option<i32>,
    pub source_if_name: Option<String>,
    pub target_if_index: Option<i32>,
    pub target_if_name: Option<String>,
    pub telemetry_eligible: bool,
    pub kind: String,
    pub active: bool,
    pub stale: bool,
    pub last_seen: Option<String>,
}

impl RelationRow {
    pub(crate) fn topology_class(&self) -> TopologyClass {
        match (self.kind.as_str(), self.evidence_class.as_deref()) {
            (_, Some("external" | "external-egress")) => TopologyClass::External,
            ("EGRESSES_TO" | "BORDER_HANDOFF" | "EXTERNAL_EGRESS", _) => TopologyClass::External,
            // Dgraph retains raw evidence names. An inferred segment may be
            // stored as ATTACHED_TO; that does not establish a physical link.
            (_, Some("inferred" | "inferred-segment")) => TopologyClass::Inferred,
            ("ATTACHED_TO", _) => TopologyClass::Endpoints,
            ("HOSTED_ON", _) => TopologyClass::Hosted,
            ("INFERRED_TO", _) => TopologyClass::Inferred,
            (_, Some("direct" | "direct-physical")) => TopologyClass::Backbone,
            (_, Some("logical" | "direct-logical")) => TopologyClass::Logical,
            (_, Some("endpoint-attachment")) => TopologyClass::Endpoints,
            (_, Some("hosted" | "hosted-virtual")) => TopologyClass::Hosted,
            _ => TopologyClass::Unknown,
        }
    }

    pub(crate) fn is_cable(&self) -> bool {
        physical_binding(self)
    }

    pub(crate) fn is_wireguard_peer(&self) -> bool {
        self.kind == "CANONICAL_TOPOLOGY"
            && self.evidence_class.as_deref() == Some("direct-logical")
            && self.role.as_deref() == Some("wireguard")
    }

    pub(crate) fn is_external_egress(&self) -> bool {
        self.kind == "EGRESSES_TO" && self.evidence_class.as_deref() == Some("external-egress")
    }

    pub fn geometry(&self) -> Relation {
        Relation {
            id: self.relation_id.clone(),
            source: self.source_id.clone(),
            target: self.target_id.clone(),
        }
    }

    pub fn canonical(edge: CanonicalEdge) -> Self {
        // AB belongs to topo.src and BA belongs to topo.dst. Never sort endpoints
        // or reconstruct their interfaces from a link key.
        Self {
            relation_id: edge.link_key().to_owned(),
            source_id: edge.source().to_owned(),
            target_id: edge.target().to_owned(),
            evidence_class: nonempty(edge.evidence_class()),
            role: (edge.evidence_class() == "direct-logical"
                && edge.protocol().eq_ignore_ascii_case("wireguard-derived"))
            .then(|| "wireguard".into()),
            source_if_index: positive(edge.local_if_index_ab()),
            source_if_name: nonempty(edge.local_if_name_ab()),
            target_if_index: positive(edge.local_if_index_ba()),
            target_if_name: nonempty(edge.local_if_name_ba()),
            telemetry_eligible: edge.telemetry_eligible(),
            kind: "CANONICAL_TOPOLOGY".into(),
            active: true,
            stale: false,
            last_seen: None,
        }
    }

    fn validate(&self) -> Result<()> {
        if self.relation_id.is_empty()
            || self.source_id.is_empty()
            || self.target_id.is_empty()
            || self.source_if_index.is_some_and(|i| i <= 0)
            || self.target_if_index.is_some_and(|i| i <= 0)
        {
            return Err("invalid persisted relation".into());
        }
        Ok(())
    }
}

fn positive(value: i32) -> Option<i32> {
    (value > 0).then_some(value)
}
fn nonempty(value: &str) -> Option<String> {
    (!value.trim().is_empty()).then(|| value.to_owned())
}

#[derive(Clone, Debug, NifMap)]
pub struct InventoryRow {
    pub id: String,
    pub label: String,
    pub importance: u8,
}

#[derive(Clone, NifMap)]
pub struct Info {
    pub layout_version: String,
    pub zmax: u8,
    pub algorithm_version: String,
    pub extent: u32,
    pub bounds: Vec<Vec<u32>>,
    pub node_count: u64,
    pub relation_count: u64,
}

pub(crate) fn is_external_position(row: &PositionRow) -> bool {
    row.component_id.starts_with("ext:")
}

pub struct WorldState {
    pub geometry: World,
    pub external_geometry: Option<World>,
    pub info: Info,
    pub relations: Arc<[RelationRow]>,
    pub internal_relation_indices: Vec<usize>,
    pub interface_degrees: Vec<[u32; 2]>,
}

impl WorldState {
    pub fn world_for_layers(&self, include_external: bool) -> &World {
        if include_external {
            self.external_geometry.as_ref().unwrap_or(&self.geometry)
        } else {
            &self.geometry
        }
    }

    pub fn world_for_revision(&self, revision: &str) -> &World {
        if let Some(ext) = self.external_geometry.as_ref() {
            if ext.detail_revision() == revision {
                return ext;
            }
        }
        &self.geometry
    }

    pub fn search(&self, id: &str) -> Option<&Position> {
        self.geometry
            .search(id)
            .or_else(|| self.external_geometry.as_ref().and_then(|w| w.search(id)))
    }

    pub fn relation_for_selection(
        &self,
        world_revision: &str,
        relation_index: usize,
    ) -> Option<(&RelationRow, [u32; 2])> {
        let index = if self
            .external_geometry
            .as_ref()
            .is_some_and(|w| w.detail_revision() == world_revision)
        {
            relation_index
        } else {
            *self.internal_relation_indices.get(relation_index)?
        };
        Some((
            self.relations.get(index)?,
            *self.interface_degrees.get(index)?,
        ))
    }
}

pub struct Builder {
    layout_version: String,
    zmax: u8,
    positions: BTreeMap<String, PositionRow>,
    relations: BTreeMap<String, RelationRow>,
    inventory: HashMap<String, InventoryRow>,
    bindings: Bindings,
}

impl Builder {
    pub fn new(layout_version: String, zmax: u8) -> Result<Self> {
        if layout_version.is_empty() || layout_version.len() > 128 || zmax > 24 {
            return Err("invalid layout metadata".into());
        }
        Ok(Self {
            layout_version,
            zmax,
            positions: BTreeMap::new(),
            relations: BTreeMap::new(),
            inventory: HashMap::new(),
            bindings: Bindings::default(),
        })
    }

    pub fn add_positions(&mut self, rows: Vec<PositionRow>) -> Result<()> {
        chunk(&rows)?;
        let mut ids = HashSet::new();
        for row in &rows {
            row.validate()?;
            if self.positions.contains_key(&row.device_id) || !ids.insert(&row.device_id) {
                return Err("duplicate persisted position".into());
            }
        }
        self.positions
            .extend(rows.into_iter().map(|r| (r.device_id.clone(), r)));
        Ok(())
    }

    pub fn add_relations(&mut self, rows: Vec<RelationRow>) -> Result<()> {
        chunk(&rows)?;
        let mut ids = HashSet::new();
        for row in &rows {
            row.validate()?;
            if self.relations.contains_key(&row.relation_id) || !ids.insert(&row.relation_id) {
                return Err("duplicate persisted relation".into());
            }
        }
        self.relations
            .extend(rows.into_iter().map(|r| (r.relation_id.clone(), r)));
        Ok(())
    }

    pub fn add_bindings(&mut self, rows: Vec<Binding>) -> Result<()> {
        self.bindings.add(rows)
    }

    pub fn add_inventory(&mut self, rows: Vec<InventoryRow>) -> Result<()> {
        chunk(&rows)?;
        let mut ids = HashSet::new();
        for row in &rows {
            if row.id.is_empty() || row.label.len() > 256 || row.importance > 2 {
                return Err("invalid inventory projection".into());
            }
            if self.inventory.contains_key(&row.id) || !ids.insert(&row.id) {
                return Err("duplicate inventory identity".into());
            }
        }
        self.inventory
            .extend(rows.into_iter().map(|r| (r.id.clone(), r)));
        Ok(())
    }

    pub fn finish(self) -> Result<Arc<WorldState>> {
        let (internal_rows, mut external_rows): (Vec<_>, Vec<_>) = self
            .relations
            .into_values()
            .filter(|row| row.active)
            .partition(|row| row.topology_class() != TopologyClass::External);
        let mut relations = normalize(internal_rows, &HashSet::new(), None);
        relations.append(&mut external_rows);
        relations.sort_by(|left, right| left.relation_id.cmp(&right.relation_id));
        build_world(
            self.layout_version,
            self.zmax,
            self.positions.values(),
            relations.into(),
        )
    }

    pub fn reconcile(self, graph: SourceGraph) -> Result<Candidate> {
        let Self {
            layout_version,
            zmax,
            positions: old_positions,
            relations: old_relations,
            mut inventory,
            bindings,
        } = self;
        let mut devices = graph.devices;
        for device in devices.values_mut() {
            if let Some(row) = inventory.remove(&device.id) {
                device.label = row.label;
                device.importance = row.importance;
            }
        }
        drop(inventory);
        let raw_links = graph.raw_links;
        let mut internal_relations = graph.relations.into_values().collect::<Vec<_>>();
        let (mut conflicts, mut alternates) =
            bindings.apply_internal(&mut internal_relations, &graph.learned_ports);
        drop(graph.learned_ports);
        let external_devices = graph.external_devices;
        let mut external_relations: Vec<RelationRow> =
            graph.external_relations.into_values().collect();
        let (egress, hidden, unplaced) =
            egress_ports(&graph.egress_claims, &external_relations, &bindings);
        for row in &mut external_relations {
            if !graph.invalid_egress.contains(&row.relation_id) {
                bindings.apply(row);
            }
            // Links beyond the read limit could share any of the router ports.
            let contested = row
                .source_if_index
                .is_some_and(|index| bindings.contests(&row.source_id, index));
            row.telemetry_eligible &=
                !graph.egress_truncated && !contested && egress.count(claimed_port(row, true)) <= 1;
        }
        let mut drawn = PortClaims::default();
        for row in &external_relations {
            drawn.add(claimed_port(row, true), None);
        }
        for row in &mut internal_relations {
            let shared = claim_sides(row).iter().any(|&source| {
                let (port, named) = port_keys(row, source, &bindings);
                let (device, index, label) = port;
                let name = index.and_then(|index| bindings.port_name(device, index));
                let port = (device, index, label.filter(|_| label != name));
                // The published degree shows a drawn link only by this key.
                let counted =
                    endpoint(row, source).0.is_none() || drawn.count(claimed_port(row, source)) > 0;
                hidden.shares(port, named)
                    || (!counted && egress.shares(port, named))
                    || name.is_some_and(|name| unplaced.contains(&(device, name)))
            });
            if shared {
                row.telemetry_eligible = false;
                conflicts.insert(row.relation_id.clone());
            }
        }
        drop((egress, hidden, unplaced, drawn));
        let mut internal = PortClaims::default();
        for row in &internal_relations {
            for &source in claim_sides(row) {
                let (port, named) = port_keys(row, source, &bindings);
                internal.add(port, named);
                if let Some(named) = named {
                    alternates
                        .entry(port.0.to_owned())
                        .or_default()
                        .insert(named);
                }
            }
        }
        for row in &mut external_relations {
            let (port, named) = port_keys(row, true, &bindings);
            let learned = row.source_if_index.is_some_and(|index| {
                alternates
                    .get(&row.source_id)
                    .is_some_and(|ports| ports.contains(&index))
            });
            row.telemetry_eligible &= !learned && !internal.shares(port, named);
        }
        drop(internal);
        let mut internal_relations = normalize(internal_relations, &conflicts, Some(&bindings));
        withhold_unproven_ports(&mut internal_relations, &alternates, &bindings);
        let pipeline_stats = publication_stats(raw_links, &internal_relations);
        drop(bindings);
        let digest = source_digest(
            &devices,
            &internal_relations,
            &external_devices,
            &external_relations,
        );
        let geometry = layout_forest(&internal_relations);
        let (old_external, old_internal): (BTreeMap<_, _>, BTreeMap<_, _>) = old_positions
            .iter()
            .map(|(k, v)| (k.clone(), v.clone()))
            .partition(|(_, row)| is_external_position(row));
        // Reject an obsolete internal drawing before allocating an incremental world.
        // External topology churn never forces an internal layout version bump.
        validate_parent_tree(&old_internal, &geometry)?;
        let prior: Vec<_> = old_internal.values().map(PositionRow::position).collect();
        let next_internal = reconcile(devices.into_values().collect(), &geometry, &prior)
            .map_err(|_| "cannot reconcile persisted world")?;
        drop(prior);
        drop(geometry);
        let next_external = if external_devices.is_empty() {
            Vec::new()
        } else {
            let base_edges: Vec<_> = internal_relations
                .iter()
                .filter(|row| row.active && !row.stale)
                .map(|row| BaseEdge {
                    source: row.source_id.clone(),
                    target: row.target_id.clone(),
                    physical: row.topology_class() == TopologyClass::Backbone,
                })
                .collect();
            let ext_geometry: Vec<_> = external_relations
                .iter()
                .map(RelationRow::geometry)
                .collect();
            let prior_external: Vec<_> = old_external.values().map(PositionRow::position).collect();
            reconcile_layer(
                &next_internal,
                &base_edges,
                external_devices.into_values().collect(),
                &ext_geometry,
                &prior_external,
            )
            .map_err(|_| "cannot reconcile external topology layer")?
        };
        let mut positions: BTreeMap<_, _> = old_positions
            .iter()
            .map(|(id, row)| {
                let mut retired = row.clone();
                retired.active = false;
                (id.clone(), retired)
            })
            .collect();
        for position in next_internal.into_iter().chain(next_external) {
            positions.insert(
                position.id.clone(),
                PositionRow::from_position(position, true),
            );
        }
        let positions: Vec<_> = positions.into_values().collect();
        let mut combined_relations = internal_relations;
        combined_relations.extend(external_relations);
        combined_relations.sort_by(|left, right| left.relation_id.cmp(&right.relation_id));
        let relations: Arc<[RelationRow]> = combined_relations.into();
        let world = build_world(layout_version, zmax, positions.iter(), relations.clone())?;
        let deltas = Deltas::new(&old_positions, &old_relations, &positions, &relations);
        let persisted_node_count = positions.iter().filter(|row| row.active).count() as u64;
        let persisted_relation_count = relations.iter().filter(|row| row.active).count() as u64;
        Ok(Candidate {
            world,
            source_digest: digest,
            positions,
            relations,
            deltas,
            pipeline_stats,
            persisted_node_count,
            persisted_relation_count,
        })
    }
}

fn chunk<T>(rows: &[T]) -> Result<()> {
    if rows.len() > PAGE_LIMIT {
        Err("page exceeds 500 rows".into())
    } else {
        Ok(())
    }
}

fn build_world<'a>(
    layout_version: String,
    zmax: u8,
    positions: impl Iterator<Item = &'a PositionRow>,
    relations: Arc<[RelationRow]>,
) -> Result<Arc<WorldState>> {
    let mut internal_active = Vec::new();
    let mut all_active = Vec::new();
    for row in positions.filter(|p| p.active) {
        let pos = row.position();
        if !is_external_position(row) {
            internal_active.push(pos.clone());
        }
        all_active.push(pos);
    }
    let internal_relation_indices: Vec<usize> = relations
        .iter()
        .enumerate()
        .filter(|(_, row)| row.topology_class() != TopologyClass::External)
        .map(|(i, _)| i)
        .collect();
    let internal_relations: Vec<RelationRow> = internal_relation_indices
        .iter()
        .map(|&i| relations[i].clone())
        .collect();
    let bounds = internal_active
        .iter()
        .fold(None::<(u32, u32, u32, u32)>, |bounds, p| {
            Some(match bounds {
                None => (p.x, p.y, p.x, p.y),
                Some((left, top, right, bottom)) => {
                    (left.min(p.x), top.min(p.y), right.max(p.x), bottom.max(p.y))
                }
            })
        })
        .map_or_else(
            || vec![vec![0, 0], vec![WORLD_EXTENT, WORLD_EXTENT]],
            |(left, top, right, bottom)| vec![vec![left, top], vec![right, bottom]],
        );
    let info = Info {
        layout_version: layout_version.clone(),
        zmax,
        algorithm_version: ALGORITHM.into(),
        extent: WORLD_EXTENT,
        bounds,
        node_count: internal_active.len() as u64,
        relation_count: internal_relations.len() as u64,
    };
    let overview: BTreeSet<_> = layout_forest(&internal_relations)
        .iter()
        .map(|edge| {
            let row = &relations[relations
                .binary_search_by(|row| row.relation_id.cmp(&edge.id))
                .unwrap()];
            (
                device_pair(&row.source_id, &row.target_id),
                row.topology_class(),
            )
        })
        .collect();
    let build_one = |active_positions: Vec<Position>,
                     rels: &[RelationRow],
                     include_ext: bool|
     -> Result<World> {
        let w = World::new_classified(
            layout_version.clone(),
            zmax,
            active_positions,
            rels.iter().map(RelationRow::geometry).collect(),
            |edge| {
                rels.binary_search_by(|row| row.relation_id.cmp(&edge.id))
                    .map(|index| rels[index].topology_class())
                    .unwrap_or_default()
            },
        )
        .map_err(|_| "invalid persisted world")?
        .with_relation_stale(|edge| {
            rels[rels
                .binary_search_by(|row| row.relation_id.cmp(&edge.id))
                .unwrap()]
            .stale
        })
        .with_relation_last_seen(|edge| {
            rels[rels
                .binary_search_by(|row| row.relation_id.cmp(&edge.id))
                .unwrap()]
            .last_seen
            .clone()
        });
        Ok(w.with_overview_relations(|edge| {
            let row = &rels[rels
                .binary_search_by(|row| row.relation_id.cmp(&edge.id))
                .unwrap()];
            if include_ext && row.topology_class() == TopologyClass::External {
                return true;
            }
            overview.contains(&(
                device_pair(&row.source_id, &row.target_id),
                row.topology_class(),
            ))
        }))
    };
    let has_external = all_active.len() > internal_active.len()
        || internal_relation_indices.len() < relations.len();
    let geometry = build_one(internal_active, &internal_relations, false)?;
    let external_geometry = if has_external {
        Some(build_one(all_active, &relations, true)?)
    } else {
        None
    };
    let interface_degrees = interface_degrees(&relations);
    Ok(Arc::new(WorldState {
        geometry,
        external_geometry,
        info,
        relations,
        internal_relation_indices,
        interface_degrees,
    }))
}

type PortKey<'a> = (&'a str, Option<i32>, Option<&'a str>);

// Distinct claims on a port identified by index, name or both. Counting the
// overlap separately keeps each lookup constant on a heavily shared port.
#[derive(Default)]
struct PortClaims<'a> {
    by_index: HashMap<(&'a str, i32), u32>,
    by_name: HashMap<(&'a str, &'a str), u32>,
    by_both: HashMap<(&'a str, i32, &'a str), u32>,
}

impl<'a> PortClaims<'a> {
    // `named` is the inventory port of the name when it differs from the index.
    fn add(&mut self, (device, index, name): PortKey<'a>, named: Option<i32>) {
        for index in index.into_iter().chain(named) {
            *self.by_index.entry((device, index)).or_default() += 1;
            if let Some(name) = name {
                *self.by_both.entry((device, index, name)).or_default() += 1;
            }
        }
        if let Some(name) = name {
            *self.by_name.entry((device, name)).or_default() += 1;
        }
    }

    fn shares(&self, port: PortKey<'_>, named: Option<i32>) -> bool {
        self.count(port) > 0 || self.count((port.0, named, None)) > 0
    }

    fn count(&self, (device, index, name): PortKey<'_>) -> u32 {
        let indexed = index.and_then(|index| self.by_index.get(&(device, index)));
        let named = name.and_then(|name| self.by_name.get(&(device, name)));
        let both = index
            .zip(name)
            .and_then(|(index, name)| self.by_both.get(&(device, index, name)));
        let [indexed, named, both] = [indexed, named, both].map(|n| n.copied().unwrap_or(0));
        indexed + named - both
    }
}

// Dedicated tunnel and WAN names are verified against inventory, so a peer
// naming one claims that port even when its own index is missing or wrong.
fn claimed_port(row: &RelationRow, source: bool) -> PortKey<'_> {
    let device = if source {
        &row.source_id
    } else {
        &row.target_id
    };
    let (index, name) = endpoint(row, source);
    let named = row.is_wireguard_peer() || row.is_external_egress();
    (device, index, name.filter(|_| named))
}

// Claims on every egress port, then those of targets Atlas never draws, then the
// names that inventory cannot place on one port. A drawn target already counts
// toward the published degree of its port.
fn egress_ports<'a>(
    claims: &'a BTreeSet<EgressClaim>,
    drawn: &[RelationRow],
    bindings: &Bindings,
) -> (PortClaims<'a>, PortClaims<'a>, HashSet<(&'a str, &'a str)>) {
    let drawn: HashSet<_> = drawn
        .iter()
        .map(|row| {
            (
                row.source_id.as_str(),
                row.target_id.as_str(),
                endpoint(row, true),
            )
        })
        .collect();
    let (mut all, mut hidden) = (PortClaims::default(), PortClaims::default());
    let mut unplaced = HashSet::new();
    for claim in claims {
        let device = claim.src_id.as_str();
        let name = claim
            .if_name
            .as_deref()
            .filter(|name| !name.trim().is_empty());
        let index = claim
            .if_index
            .and_then(|v| i32::try_from(v).ok())
            .and_then(positive);
        let named = name.and_then(|name| {
            bindings
                .named_port(device, name)
                .or_else(|| bindings.tunnel_port(device, name))
        });
        let placed = index.and_then(|index| bindings.port_name(device, index));
        if let Some(name) = name.filter(|_| named.is_none() && placed != name) {
            unplaced.insert((device, name));
        }
        let (port, named) = resolve_keys((device, index, name), named);
        all.add(port, named);
        if !drawn.contains(&(device, claim.dst_id.as_str(), (index, name))) {
            hidden.add(port, named);
        }
    }
    (all, hidden, unplaced)
}

// Inventory supplies a missing index. A name that belongs to another port
// keeps that port as a second claim.
fn resolve_keys(
    (device, index, name): PortKey<'_>,
    named: Option<i32>,
) -> (PortKey<'_>, Option<i32>) {
    let index = index.or(named);
    ((device, index, name), named.filter(|_| named != index))
}

fn port_keys<'a>(
    row: &'a RelationRow,
    source: bool,
    bindings: &Bindings,
) -> (PortKey<'a>, Option<i32>) {
    let (index, name) = endpoint(row, source);
    let device = claimed_port(row, source).0;
    let named = name.and_then(|name| {
        if row.is_wireguard_peer() {
            bindings.tunnel_port(device, name)
        } else {
            bindings.named_port(device, name)
        }
    });
    resolve_keys((device, index, name), named)
}

// The ends of a current relation that identify a port it would be measured on.
fn claim_sides(row: &RelationRow) -> &'static [bool] {
    if row.stale || !row.active {
        return &[];
    }
    match (row.kind.as_str(), row.evidence_class.as_deref()) {
        _ if row.is_cable() || row.is_wireguard_peer() => &[true, false],
        ("ATTACHED_TO", Some("direct-physical")) | ("HOSTED_ON", Some("hosted-virtual")) => {
            &[false]
        }
        _ => &[],
    }
}

fn link_key<'a>(
    row: &'a RelationRow,
    source: bool,
    bindings: &Bindings,
) -> (&'a str, PortKey<'a>, PortKey<'a>) {
    let end = |source| {
        let (device, index, name) = port_keys(row, source, bindings).0;
        (device, index, name.filter(|_| index.is_none()))
    };
    (&row.kind, end(source), end(!source))
}

// The published degree counts only indexed claims. Withhold a port that another
// link identifies without an index, or whose index has several owners. Alternates
// are ports claimed beyond the indices: by a label that contradicts its index, or
// by learned evidence that could not bind its cable.
fn withhold_unproven_ports(
    rows: &mut [RelationRow],
    alternates: &HashMap<String, HashSet<i32>>,
    bindings: &Bindings,
) {
    let mut indexed = HashSet::new();
    for row in rows.iter() {
        for &source in claim_sides(row) {
            if endpoint(row, source).0.is_some() {
                indexed.insert(link_key(row, source, bindings));
            }
        }
    }
    let mut unindexed = PortClaims::default();
    // Tunnels already count each other by name in the published degree.
    let mut tunnels = HashSet::new();
    for row in rows.iter() {
        for &source in claim_sides(row) {
            if row.is_wireguard_peer() {
                if endpoint(row, source).0.is_none() {
                    let ((device, index, _), _) = port_keys(row, source, bindings);
                    tunnels.extend(index.map(|index| (device, index)));
                }
                continue;
            }
            // A second report of an indexed link is not another claim.
            if endpoint(row, source).0.is_none()
                && !indexed.contains(&link_key(row, source, bindings))
            {
                let ((device, index, name), named) = port_keys(row, source, bindings);
                // Ports can share a chassis address, so it names none of them.
                let name = name.filter(|name| !is_mac(name));
                unindexed.add((device, index, name), named);
            }
        }
    }
    let unproven: Vec<_> = rows
        .iter()
        .map(|row| {
            claim_sides(row).iter().any(|&source| {
                let (port, named) = port_keys(row, source, bindings);
                let (device, _, _) = port;
                endpoint(row, source).0.is_some_and(|index| {
                    bindings.contests(device, index)
                        || alternates
                            .get(device)
                            .is_some_and(|ports| ports.contains(&index))
                        || (!row.is_wireguard_peer() && tunnels.contains(&(device, index)))
                        || unindexed.shares(port, named)
                        || unindexed.count((device, None, bindings.port_name(device, index))) > 0
                })
            })
        })
        .collect();
    for (row, unproven) in rows.iter_mut().zip(unproven) {
        row.telemetry_eligible &= !unproven;
    }
}

fn interface_degrees(relations: &[RelationRow]) -> Vec<[u32; 2]> {
    let mut claims = PortClaims::default();
    for row in relations {
        let sides: &[bool] = match row.dedicated_endpoint() {
            Some(Side::Both) => &[true, false],
            Some(Side::Source) => &[true],
            Some(Side::Target) => &[false],
            // A second peer still shares the local counter when its own
            // inventory is incomplete and it cannot itself be measured.
            None if row.is_cable() || row.is_wireguard_peer() => &[true, false],
            None if row.is_external_egress() => &[true],
            None => claim_sides(row),
        };
        for &source in sides {
            claims.add(claimed_port(row, source), None);
        }
    }
    relations
        .iter()
        .map(|row| {
            [true, false].map(|source| match claimed_port(row, source) {
                (_, None, _) => 0,
                port => claims.count(port),
            })
        })
        .collect()
}

fn physical_binding(row: &RelationRow) -> bool {
    row.kind == "CANONICAL_TOPOLOGY"
        && physical_class(row)
        && row.role.as_ref().is_none_or(|role| role.is_empty())
}

/// Typed graph conversion is a production boundary shared by the reader and reconciler.
pub struct SourceGraph {
    pub devices: BTreeMap<String, Device>,
    pub relations: BTreeMap<String, RelationRow>,
    pub external_devices: BTreeMap<String, Device>,
    pub external_relations: BTreeMap<String, RelationRow>,
    /// External relations whose evidence supplied an index no port can have.
    pub invalid_egress: HashSet<String>,
    pub egress_truncated: bool,
    /// Every current egress of a device, including targets Atlas never draws.
    pub egress_claims: BTreeSet<EgressClaim>,
    /// Admitted view edges before duplicate evidence is collapsed.
    pub raw_links: u64,
    pub learned_ports: HashSet<String>,
}

impl SourceGraph {
    #[allow(dead_code)]
    pub fn from_view(view: TopologyView) -> Result<Self> {
        Self::from_view_with_egress(view, None)
    }

    pub fn from_view_with_egress(
        view: TopologyView,
        egress: Option<EgressTopologyResult>,
    ) -> Result<Self> {
        let (nodes, edges, mut egress_claims) = view.into_parts();
        let raw_links = edges.len() as u64;
        let mut devices = admit_devices(nodes)?;
        let mut relations = BTreeMap::new();
        let mut learned_ports = HashSet::new();
        for edge in edges {
            if !edge.stale()
                && matches!(edge.kind(), "ATTACHED_TO" | "INFERRED_TO")
                && edge.edge().evidence_class() == "inferred-segment"
                && edge.edge().protocol().eq_ignore_ascii_case("snmp-l2")
            {
                learned_ports.insert(edge.edge().link_key().to_owned());
            }
            let stale = edge.stale();
            let seen = edge.last_seen().map(str::to_owned);
            let kind = edge.kind().to_owned();
            let mut row = RelationRow::canonical(edge.into_edge());
            row.kind = kind;
            row.stale = stale;
            row.last_seen = seen;
            if row.kind != "CANONICAL_TOPOLOGY" || stale {
                row.telemetry_eligible = false;
            }
            insert_relation(&mut devices, &mut relations, row)?;
        }
        let egress_truncated = egress.as_ref().is_some_and(|result| result.truncated);
        let (external_devices, external_relations, invalid_egress) = match egress {
            Some(mut result) => {
                egress_claims.append(&mut result.claims);
                admit_external_egress(&devices, result)
            }
            None => Default::default(),
        };
        Ok(Self {
            devices,
            relations,
            external_devices,
            external_relations,
            invalid_egress,
            egress_truncated,
            egress_claims,
            raw_links,
            learned_ports,
        })
    }
}

fn admit_external_egress(
    internal_devices: &BTreeMap<String, Device>,
    egress: EgressTopologyResult,
) -> (
    BTreeMap<String, Device>,
    BTreeMap<String, RelationRow>,
    HashSet<String>,
) {
    let mut candidate_nodes = BTreeMap::new();
    for node in egress.external_nodes {
        if node.kind != "ASN"
            || node.id.trim().is_empty()
            || internal_devices.contains_key(&node.id)
        {
            continue;
        }
        let label = bounded_label(
            node.label
                .as_deref()
                .filter(|v| !v.trim().is_empty())
                .or_else(|| node.ip.as_deref().filter(|v| !v.trim().is_empty()))
                .unwrap_or(&node.id),
        );
        candidate_nodes
            .entry(node.id.clone())
            .or_insert_with(|| Device {
                id: node.id,
                label,
                importance: 1,
            });
    }
    let mut external_relations = BTreeMap::new();
    let mut invalid_egress = HashSet::new();
    let mut referenced_external = HashSet::new();
    for edge in egress.edges {
        if edge.kind != "EGRESSES_TO"
            || edge.src_id.trim().is_empty()
            || edge.dst_id.trim().is_empty()
            || edge.src_id == edge.dst_id
        {
            continue;
        }
        if !internal_devices.contains_key(&edge.src_id)
            || !candidate_nodes.contains_key(&edge.dst_id)
        {
            continue;
        }
        let kind = edge.kind;
        let source_if_name = edge.if_name.as_deref().and_then(nonempty);
        let relation_id = match source_if_name.as_deref() {
            Some(if_name) => format!("ext:{kind}:{}[{if_name}]->{}", edge.src_id, edge.dst_id),
            None => format!("ext:{kind}:{}->{}", edge.src_id, edge.dst_id),
        };
        let row = RelationRow {
            relation_id: relation_id.clone(),
            source_id: edge.src_id.clone(),
            target_id: edge.dst_id.clone(),
            evidence_class: Some("external-egress".into()),
            role: edge.egress_source.as_deref().and_then(nonempty),
            source_if_index: edge
                .if_index
                .and_then(|v| i32::try_from(v).ok())
                .and_then(positive),
            source_if_name,
            target_if_index: None,
            target_if_name: None,
            telemetry_eligible: false,
            kind,
            active: true,
            stale: false,
            last_seen: edge.last_seen.as_deref().and_then(nonempty),
        };
        if row.validate().is_ok() {
            if edge.if_index.is_some() && row.source_if_index.is_none() {
                invalid_egress.insert(relation_id.clone());
            }
            referenced_external.insert(edge.dst_id);
            external_relations.entry(relation_id).or_insert(row);
        }
    }
    candidate_nodes.retain(|id, _| referenced_external.contains(id));
    (candidate_nodes, external_relations, invalid_egress)
}

fn admit_devices(nodes: Vec<dgraph_topology::CanonicalDevice>) -> Result<BTreeMap<String, Device>> {
    let mut devices = BTreeMap::new();
    for node in nodes {
        let label = node
            .hostname()
            .filter(|value| !value.trim().is_empty())
            .or_else(|| node.ip().filter(|value| !value.trim().is_empty()))
            .unwrap_or(node.id());
        let device = Device {
            id: node.id().to_owned(),
            label: bounded_label(label),
            importance: 2,
        };
        if device.id.is_empty() {
            return Err("empty canonical device identity".into());
        }
        devices
            .entry(device.id.clone())
            .and_modify(|old: &mut Device| {
                if device.label < old.label {
                    old.label.clone_from(&device.label);
                }
            })
            .or_insert(device);
    }
    Ok(devices)
}

fn insert_relation(
    devices: &mut BTreeMap<String, Device>,
    relations: &mut BTreeMap<String, RelationRow>,
    row: RelationRow,
) -> Result<()> {
    row.validate()?;
    for id in [&row.source_id, &row.target_id] {
        devices.entry(id.clone()).or_insert_with(|| Device {
            id: id.clone(),
            label: bounded_label(id),
            importance: 2,
        });
    }
    if relations.insert(row.relation_id.clone(), row).is_some() {
        return Err("duplicate canonical relation".into());
    }
    Ok(())
}

fn physical_class(row: &RelationRow) -> bool {
    matches!(
        row.evidence_class.as_deref(),
        Some("direct-physical") | Some("direct")
    )
}

// A conflicting report of a cable also withholds the reports it coalesces with.
fn normalize(
    rows: impl IntoIterator<Item = RelationRow>,
    conflicts: &HashSet<String>,
    bindings: Option<&Bindings>,
) -> Vec<RelationRow> {
    let rows: Vec<RelationRow> = rows.into_iter().collect();
    if rows.len() < 2 {
        return rows;
    }
    let mut groups: HashMap<(&str, &str), Vec<usize>> = HashMap::new();
    for (index, row) in rows.iter().enumerate() {
        groups
            .entry(device_pair(&row.source_id, &row.target_id))
            .or_default()
            .push(index);
    }
    let mut kept = Vec::new();
    for members in groups.into_values() {
        let canonicalized = canonicalize_colon_hex_aliases(&rows, &members, bindings);
        let mut resolved: Vec<_> = canonicalized
            .iter()
            .map(|(original, was_hex_alias)| {
                let mut row = original.clone();
                for source in [true, false] {
                    if endpoint(original, source).0.is_some() {
                        continue;
                    }
                    let device = if source {
                        &original.source_id
                    } else {
                        &original.target_id
                    };
                    let indices: HashSet<_> = canonicalized
                        .iter()
                        .map(|(other, _)| other)
                        .filter(|other| compatible_link(original, other))
                        .filter_map(|other| port(other, device).0)
                        .collect();
                    if indices.len() == 1 {
                        absorb(&mut row, source, (indices.into_iter().next(), None));
                    }
                }
                (row, *was_hex_alias)
            })
            .collect();
        // Resolve complete bindings before aliases. An alias compatible with
        // two distinct port pairs is ambiguous; it must not join those cables.
        resolved.sort_by_key(|(row, was_hex_alias)| {
            (
                std::cmp::Reverse(
                    usize::from(row.source_if_index.is_some())
                        + usize::from(row.target_if_index.is_some()),
                ),
                row.stale,
                *was_hex_alias,
                row.relation_id.clone(),
            )
        });
        let mut links: Vec<(RelationRow, bool, bool)> = Vec::new();
        for (row, was_hex_alias) in &resolved {
            let matches: Vec<_> = links
                .iter()
                .enumerate()
                .filter(|(_, (link, _, _))| compatible_link(link, row))
                .map(|(i, _)| i)
                .collect();
            let conflict = conflicts.contains(&row.relation_id);
            if let [index] = matches.as_slice() {
                let (keeper, conflicted, keeper_hex) = &mut links[*index];
                *conflicted |= conflict;
                if prefer(row, *was_hex_alias, keeper, *keeper_hex) {
                    let old = std::mem::replace(keeper, row.clone());
                    *keeper_hex = *was_hex_alias;
                    merge_ports(keeper, &old);
                } else {
                    merge_ports(keeper, row);
                }
            } else {
                links.push((row.clone(), conflict, *was_hex_alias));
            }
        }
        kept.extend(links.into_iter().map(|(mut row, conflicted, _)| {
            row.telemetry_eligible &= !conflicted;
            row
        }));
    }
    kept.sort_by(|left, right| left.relation_id.cmp(&right.relation_id));
    kept
}

// Legacy LLDP reports formatted 6-byte printable port IDs as colon-hex. Only
// coalesce an exact reversible alias during inventory-backed reconciliation
// when an active, non-stale physical cable on the same positive anchor index
// carries that exact plain label, every remote index claimed by inventory or
// anchor-compatible reports agrees, and inventory has no conflicting or
// ambiguous MAC/name claim for either label. Cold reload (`bindings: None`)
// must preserve the published relations exactly so inventory-rejected pairs
// never collapse.
fn canonicalize_colon_hex_aliases(
    rows: &[RelationRow],
    members: &[usize],
    bindings: Option<&Bindings>,
) -> Vec<(RelationRow, bool)> {
    let Some(inventory) = bindings else {
        return members
            .iter()
            .map(|&index| (rows[index].clone(), false))
            .collect();
    };
    members
        .iter()
        .map(|&index| {
            let original = &rows[index];
            let mut row = original.clone();
            let mut was_hex_alias = false;
            if original.is_cable() && original.active {
                for remote_is_source in [false, true] {
                    let Some(anchor_idx) = endpoint(original, !remote_is_source).0 else {
                        continue;
                    };
                    if anchor_idx <= 0 {
                        continue;
                    }
                    let (anchor_dev, remote_dev) = if remote_is_source {
                        (original.target_id.as_str(), original.source_id.as_str())
                    } else {
                        (original.source_id.as_str(), original.target_id.as_str())
                    };
                    let (remote_idx, Some(hex_label)) = endpoint(original, remote_is_source) else {
                        continue;
                    };
                    let Some(plain) = decode_colon_hex_ascii(hex_label) else {
                        continue;
                    };
                    let name_port = inventory.name_port(remote_dev, &plain);
                    match inventory.mac_port(remote_dev, hex_label) {
                        Some(None) => continue,
                        Some(Some(mac_idx)) if name_port != Some(Some(mac_idx)) => continue,
                        _ => {}
                    }
                    if name_port == Some(None) {
                        continue;
                    }
                    let mut corroborated = false;
                    let mut remote_indices: HashSet<i32> =
                        remote_idx.into_iter().chain(name_port.flatten()).collect();
                    for &other_index in members {
                        if other_index == index {
                            continue;
                        }
                        let other = &rows[other_index];
                        if !other.is_cable()
                            || other.kind != original.kind
                            || other.evidence_class != original.evidence_class
                            || other.role != original.role
                        {
                            continue;
                        }
                        let other_anchor = port(other, anchor_dev);
                        if !ports_compatible(endpoint(original, !remote_is_source), other_anchor) {
                            continue;
                        }
                        let (other_remote_idx, other_remote_label) = port(other, remote_dev);
                        let Some(other_label) = other_remote_label else {
                            continue;
                        };
                        let same_label = other_label == plain;
                        if !same_label
                            && decode_colon_hex_ascii(other_label).as_deref()
                                != Some(plain.as_str())
                        {
                            continue;
                        }
                        remote_indices.extend(other_remote_idx);
                        corroborated |= other_anchor.0 == Some(anchor_idx)
                            && same_label
                            && other.active
                            && !other.stale;
                    }
                    if corroborated && remote_indices.len() <= 1 {
                        if remote_is_source {
                            row.source_if_name = Some(plain);
                        } else {
                            row.target_if_name = Some(plain);
                        }
                        was_hex_alias = true;
                    }
                }
            }
            (row, was_hex_alias)
        })
        .collect()
}

// A persisted drawing only describes the tree that authored it. Deleted
// endpoints remain part of that comparison, so removal also rebuilds the tree.
fn validate_parent_tree(
    positions: &BTreeMap<String, PositionRow>,
    forest: &[Relation],
) -> Result<()> {
    if positions.is_empty() {
        return Ok(());
    }
    let persisted: HashSet<_> = positions
        .values()
        .filter(|row| row.active)
        .filter_map(|row| {
            row.parent_id
                .as_deref()
                .map(|parent| device_pair(&row.device_id, parent))
        })
        .collect();
    if forest.len() != persisted.len()
        || forest
            .iter()
            .any(|edge| !persisted.contains(&device_pair(&edge.source, &edge.target)))
    {
        return Err("layout_tree_changed".into());
    }
    Ok(())
}

// Filter before union-find so historical associations cannot join AP components
// through an endpoint, including clients associated on multiple radios.
fn association_candidates(rows: &[RelationRow]) -> Vec<&RelationRow> {
    let mut candidates = Vec::with_capacity(rows.len());
    let mut clients = HashMap::new();
    for row in rows {
        if row.kind != "ATTACHED_TO"
            || row.evidence_class.as_deref() != Some("endpoint-attachment")
            || row.source_if_name.as_deref() != Some("wireless")
        {
            candidates.push(row);
            continue;
        }
        if row.stale {
            continue;
        }
        let key = &row.target_id;
        let seen = row
            .last_seen
            .as_deref()
            .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok());
        let priority = (seen, std::cmp::Reverse(&row.relation_id));
        let best = clients.entry(key).or_insert((priority, row));
        if priority > best.0 {
            *best = (priority, row);
        }
    }
    candidates.extend(clients.into_values().map(|(_, row)| row));
    candidates
}

// Select a trusted spanning forest before ELK, using stable identities to
// break equal-trust ties among eligible relations.
// Cross-links stay in WorldState; only the parent forest is reduced, so tile
// zoom never authors new network bindings.
fn layout_forest(rows: &[RelationRow]) -> Vec<Relation> {
    let index: HashMap<_, _> = rows
        .iter()
        .flat_map(|row| [row.source_id.as_str(), row.target_id.as_str()])
        .collect::<BTreeSet<_>>()
        .into_iter()
        .enumerate()
        .map(|(i, id)| (id, i))
        .collect();
    // A bridge learns guest MACs through the hypervisor uplink. Prefer
    // the host attachment over a parallel guest observation before the
    // stable ID tie-break. Retain the observation in the detail index.
    let guests: HashSet<_> = rows
        .iter()
        .filter(|row| !row.stale && row.topology_class() == TopologyClass::Hosted)
        .map(|row| row.source_id.as_str())
        .collect();
    let guest_attachment = |row: &RelationRow| {
        matches!(row.kind.as_str(), "ATTACHED_TO" | "INFERRED_TO")
            && guests.contains(row.target_id.as_str())
    };
    let mut candidates = association_candidates(rows);
    candidates.sort_unstable_by(|left, right| {
        (
            u8::from(left.stale),
            trust_rank(left),
            guest_attachment(left),
            device_pair(&left.source_id, &left.target_id),
            &left.relation_id,
        )
            .cmp(&(
                u8::from(right.stale),
                trust_rank(right),
                guest_attachment(right),
                device_pair(&right.source_id, &right.target_id),
                &right.relation_id,
            ))
    });
    let mut parent: Vec<_> = (0..index.len()).collect();
    let mut rank = vec![0; index.len()];
    let mut forest = Vec::with_capacity(index.len());
    for row in candidates {
        let left = index[row.source_id.as_str()];
        let right = index[row.target_id.as_str()];
        if find(&mut parent, left) != find(&mut parent, right) {
            union(&mut parent, &mut rank, left, right);
            forest.push(row.geometry());
        }
    }
    forest
}

fn trust_rank(row: &RelationRow) -> u8 {
    match row.topology_class() {
        TopologyClass::Backbone => 0,
        TopologyClass::Logical => 1,
        TopologyClass::Hosted => 2,
        TopologyClass::Endpoints => 3,
        TopologyClass::Inferred => 4,
        _ => 5,
    }
}

pub(super) fn device_pair<'a>(source: &'a str, target: &'a str) -> (&'a str, &'a str) {
    if source <= target {
        (source, target)
    } else {
        (target, source)
    }
}

fn compatible_link(left: &RelationRow, right: &RelationRow) -> bool {
    if left.kind != right.kind
        || left.evidence_class != right.evidence_class
        || left.role != right.role
    {
        return false;
    }
    let aligned = left.source_id == right.source_id && left.target_id == right.target_id;
    let swapped = left.source_id == right.target_id && left.target_id == right.source_id;
    (aligned && same_ports(left, right, false)) || (swapped && same_ports(left, right, true))
}

fn same_ports(left: &RelationRow, right: &RelationRow, swapped: bool) -> bool {
    ports_compatible(endpoint(left, true), endpoint(right, !swapped))
        && ports_compatible(endpoint(left, false), endpoint(right, swapped))
}

fn endpoint(row: &RelationRow, source: bool) -> (Option<i32>, Option<&str>) {
    if source {
        (row.source_if_index, row.source_if_name.as_deref())
    } else {
        (row.target_if_index, row.target_if_name.as_deref())
    }
}

fn port<'a>(row: &'a RelationRow, device: &str) -> (Option<i32>, Option<&'a str>) {
    if device == row.source_id {
        (row.source_if_index, row.source_if_name.as_deref())
    } else {
        (row.target_if_index, row.target_if_name.as_deref())
    }
}

fn ports_compatible(left: (Option<i32>, Option<&str>), right: (Option<i32>, Option<&str>)) -> bool {
    // Indexes identify interfaces; names may differ between discovery sources.
    // Names resolve an alias only when at least one side lacks an index.
    if let (Some(left), Some(right)) = (left.0, right.0) {
        return left == right;
    }
    let index_conflict = matches!((left.0, right.0), (Some(a), Some(b)) if a != b);
    let name_conflict = matches!((left.1, right.1), (Some(a), Some(b)) if a != b);
    let shared = matches!((left.0, right.0), (Some(a), Some(b)) if a == b)
        || matches!((left.1, right.1), (Some(a), Some(b)) if a == b);
    !index_conflict && !name_conflict && shared
}

fn prefer(
    candidate: &RelationRow,
    candidate_hex_alias: bool,
    keeper: &RelationRow,
    keeper_hex_alias: bool,
) -> bool {
    match (candidate.stale, keeper.stale) {
        (false, true) => true,
        (true, false) => false,
        _ => match (candidate.telemetry_eligible, keeper.telemetry_eligible) {
            (true, false) => true,
            (false, true) => false,
            _ => match (physical_class(candidate), physical_class(keeper)) {
                (true, false) => true,
                (false, true) => false,
                _ => match (candidate_hex_alias, keeper_hex_alias) {
                    (false, true) => true,
                    (true, false) => false,
                    _ => match (&candidate.last_seen, &keeper.last_seen) {
                        (Some(candidate_seen), Some(keeper_seen))
                            if candidate_seen != keeper_seen =>
                        {
                            candidate_seen > keeper_seen
                        }
                        (Some(_), None) => true,
                        (None, Some(_)) => false,
                        _ => candidate.relation_id < keeper.relation_id,
                    },
                },
            },
        },
    }
}

fn merge_ports(keeper: &mut RelationRow, other: &RelationRow) {
    let source = keeper.source_id.clone();
    let target = keeper.target_id.clone();
    absorb(keeper, true, port(other, &source));
    absorb(keeper, false, port(other, &target));
}

fn absorb(row: &mut RelationRow, source_side: bool, observed: (Option<i32>, Option<&str>)) {
    let (index, name) = if source_side {
        (&mut row.source_if_index, &mut row.source_if_name)
    } else {
        (&mut row.target_if_index, &mut row.target_if_name)
    };
    if index.is_none() {
        *index = observed.0;
    }
    if name.is_none() {
        *name = observed.1.map(str::to_owned);
    }
}

fn find(parent: &mut [usize], mut index: usize) -> usize {
    while parent[index] != index {
        parent[index] = parent[parent[index]];
        index = parent[index];
    }
    index
}

fn union(parent: &mut [usize], rank: &mut [u8], left: usize, right: usize) {
    let mut left = find(parent, left);
    let mut right = find(parent, right);
    if left == right {
        return;
    }
    if rank[left] < rank[right] {
        std::mem::swap(&mut left, &mut right);
    }
    parent[right] = left;
    if rank[left] == rank[right] {
        rank[left] = rank[left].saturating_add(1);
    }
}

fn bounded_label(value: &str) -> String {
    let mut end = value.len().min(256);
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    value[..end].to_owned()
}

// Length-prefixed fields avoid delimiter collisions; order is canonical and does
// not depend on Dgraph UIDs, request pages, refresh time, rates, or status.
fn source_digest(
    devices: &BTreeMap<String, Device>,
    relations: &[RelationRow],
    external_devices: &BTreeMap<String, Device>,
    external_relations: &[RelationRow],
) -> String {
    let mut hash = Sha256::new();
    field(&mut hash, "topology-world-source-v1");
    hash.update((devices.len() as u64).to_be_bytes());
    for d in devices.values() {
        field(&mut hash, &d.id);
        field(&mut hash, &d.label);
        hash.update([d.importance]);
    }
    hash.update((relations.len() as u64).to_be_bytes());
    for r in relations {
        hash_relation(&mut hash, r);
    }
    if !external_devices.is_empty() || !external_relations.is_empty() {
        field(&mut hash, "topology-world-external-v1");
        hash.update((external_devices.len() as u64).to_be_bytes());
        for d in external_devices.values() {
            field(&mut hash, &d.id);
            field(&mut hash, &d.label);
            hash.update([d.importance]);
        }
        hash.update((external_relations.len() as u64).to_be_bytes());
        for r in external_relations {
            hash_relation(&mut hash, r);
        }
    }
    hash.finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn hash_relation(hash: &mut Sha256, r: &RelationRow) {
    for value in [&r.relation_id, &r.source_id, &r.target_id] {
        field(hash, value);
    }
    for value in [
        &r.evidence_class,
        &r.role,
        &r.source_if_name,
        &r.target_if_name,
    ] {
        hash.update([u8::from(value.is_some())]);
        if let Some(value) = value {
            field(hash, value);
        }
    }
    for index in [r.source_if_index, r.target_if_index] {
        hash.update(index.unwrap_or(0).to_be_bytes());
    }
    hash.update([u8::from(r.telemetry_eligible)]);
    hash.update([u8::from(r.stale)]);
    hash.update([u8::from(r.last_seen.is_some())]);
    if let Some(seen) = &r.last_seen {
        field(hash, seen);
    }
    field(hash, &r.kind);
}

fn field(hash: &mut Sha256, value: &str) {
    hash.update((value.len() as u64).to_be_bytes());
    hash.update(value.as_bytes());
}

pub struct Candidate {
    pub world: Arc<WorldState>,
    pub source_digest: String,
    pub positions: Vec<PositionRow>,
    pub relations: Arc<[RelationRow]>,
    pub deltas: Deltas,
    pub pipeline_stats: PipelineStats,
    /// Active position and relation rows this candidate hands to persistence,
    /// external layer included. Publication verifies the recorded counts
    /// against every active persisted row, so they must not be `Info`'s
    /// internal-only view counts.
    pub persisted_node_count: u64,
    pub persisted_relation_count: u64,
}

/// Counts taken from the relations already admitted for this publication.
#[derive(Clone, Debug, NifMap)]
pub struct PipelineStats {
    pub raw_links: u64,
    pub unique_pairs: u64,
    pub final_edges: u64,
    pub final_direct: u64,
    pub final_inferred: u64,
    pub final_attachment: u64,
    pub edge_class_backbone: u64,
    pub edge_class_logical: u64,
    pub edge_class_attachment: u64,
    pub edge_class_inferred: u64,
    pub edge_class_hosted: u64,
    pub edge_class_unknown: u64,
    pub edge_class_observed: Option<u64>,
    pub backbone_edge_count: u64,
}

fn publication_stats(raw_links: u64, relations: &[RelationRow]) -> PipelineStats {
    let mut pairs = BTreeSet::new();
    let mut direct = 0u64;
    let mut inferred = 0u64;
    let mut attachment = 0u64;
    let mut backbone = 0u64;
    let mut logical = 0u64;
    let mut hosted = 0u64;
    let mut unknown = 0u64;
    for row in relations {
        pairs.insert(device_pair(&row.source_id, &row.target_id));
        match row.topology_class() {
            TopologyClass::Backbone => {
                direct += 1;
                backbone += 1;
            }
            TopologyClass::Logical => logical += 1,
            TopologyClass::Hosted => hosted += 1,
            TopologyClass::Endpoints => attachment += 1,
            TopologyClass::Inferred => inferred += 1,
            TopologyClass::External => {}
            TopologyClass::Unknown => unknown += 1,
        }
    }
    PipelineStats {
        raw_links,
        unique_pairs: pairs.len() as u64,
        final_edges: relations.len() as u64,
        final_direct: direct,
        final_inferred: inferred,
        final_attachment: attachment,
        edge_class_backbone: backbone,
        edge_class_logical: logical,
        edge_class_attachment: attachment,
        edge_class_inferred: inferred,
        edge_class_hosted: hosted,
        edge_class_unknown: unknown,
        edge_class_observed: None,
        backbone_edge_count: backbone,
    }
}

#[derive(Clone, NifMap)]
pub struct PositionUpdate {
    pub device_id: String,
    pub label: String,
    pub min_zoom: u8,
}

#[derive(Default)]
pub struct Deltas {
    pub insert_positions: Vec<usize>,
    pub update_positions: Vec<PositionUpdate>,
    pub relocate_positions: Vec<usize>,
    pub activate_device_ids: Vec<String>,
    pub deactivate_device_ids: Vec<String>,
    pub upsert_relations: Vec<usize>,
    pub deactivate_relation_ids: Vec<String>,
}

impl Deltas {
    fn new(
        old_positions: &BTreeMap<String, PositionRow>,
        old_relations: &BTreeMap<String, RelationRow>,
        positions: &[PositionRow],
        relations: &[RelationRow],
    ) -> Self {
        let mut delta = Self::default();
        for (i, row) in positions.iter().enumerate() {
            match old_positions.get(&row.device_id) {
                None => delta.insert_positions.push(i),
                Some(old) => {
                    if row.label != old.label || row.min_zoom != old.min_zoom {
                        delta.update_positions.push(PositionUpdate {
                            device_id: row.device_id.clone(),
                            label: row.label.clone(),
                            min_zoom: row.min_zoom,
                        });
                    }
                    if is_external_position(row)
                        && is_external_position(old)
                        && !row.same_placement(old)
                    {
                        delta.relocate_positions.push(i);
                    }
                    if row.active && !old.active {
                        delta.activate_device_ids.push(row.device_id.clone());
                    }
                    if !row.active && old.active {
                        delta.deactivate_device_ids.push(row.device_id.clone());
                    }
                }
            }
        }
        let mut retained = HashSet::with_capacity(relations.len());
        for (i, row) in relations.iter().enumerate() {
            retained.insert(row.relation_id.as_str());
            if old_relations.get(&row.relation_id) != Some(row) {
                delta.upsert_relations.push(i);
            }
        }
        delta.deactivate_relation_ids = old_relations
            .values()
            .filter(|r| r.active && !retained.contains(r.relation_id.as_str()))
            .map(|r| r.relation_id.clone())
            .collect();
        delta
    }
}

pub fn page_range(
    length: usize,
    cursor: usize,
    limit: usize,
) -> Result<(std::ops::Range<usize>, Option<usize>)> {
    if limit == 0 || limit > PAGE_LIMIT || cursor > length {
        return Err("invalid page".into());
    }
    let end = cursor.saturating_add(limit).min(length);
    Ok((cursor..end, (end < length).then_some(end)))
}
