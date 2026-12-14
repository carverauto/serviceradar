use std::collections::{BTreeSet, HashMap, HashSet, VecDeque};

use sha2::{Digest, Sha256};

use crate::{BaseEdge, Cell, Device, Error, Position, Relation};

/// Build a deterministic hierarchical placement, or add to a persisted one.
/// Supply inactive positions too: a returning identity reuses its old location,
/// and another device cannot occupy its reservation in the meantime.
pub fn reconcile(
    mut devices: Vec<Device>,
    relations: &[Relation],
    previous: &[Position],
) -> Result<Vec<Position>, Error> {
    devices.sort_unstable_by(|a, b| a.id.cmp(&b.id));
    let index = device_index(&devices)?;
    let adjacency = adjacency(&index, relations, devices.len())?;
    let known = previous_index(previous)?;
    let mut slots = ComponentSlots::from_previous(previous);
    let mut cells = ComponentCells::new(previous)?;
    let forest = forest(&devices, &adjacency, &known);
    let fresh_tree: Vec<_> = forest
        .iter()
        .filter(|tree| {
            !tree
                .iter()
                .any(|(i, _)| known.contains_key(devices[*i].id.as_str()))
        })
        .flatten()
        .copied()
        .collect();
    let component_depth = previous.iter().map(|p| p.component.z).min().unwrap_or(1);
    let mut positions: Vec<Option<Position>> = vec![None; devices.len()];

    // Reserve a single envelope for the composed fresh forest, so isolated
    // devices do not receive the same world area as a large connected fan.
    // Semantic component IDs and real parent bindings remain independent.
    let fresh = if fresh_tree.is_empty() {
        None
    } else {
        let drawing = compose_elk(&fresh_tree)?;
        let finest = crate::elk_hierarchy::finest_cell(&drawing, fresh_tree.len())?;
        let component = cells.reserve(&devices[fresh_tree[0].0].id, component_depth, finest)?;
        let geometry = crate::elk_hierarchy::project(&drawing, component, fresh_tree.len())?;
        Some((
            component,
            geometry,
            depth_for(fresh_tree.len().saturating_mul(4)),
        ))
    };
    for tree in forest {
        let anchor = tree
            .iter()
            .find_map(|(i, _)| known.get(devices[*i].id.as_str()).copied());
        let root = tree[0].0;
        let component = anchor.map_or_else(|| fresh.as_ref().unwrap().0, |p| p.component);
        let component_id =
            anchor.map_or_else(|| devices[root].id.clone(), |p| p.component_id.clone());
        let placement_depth =
            anchor.map_or_else(|| fresh.as_ref().unwrap().2, |p| p.placement_depth);
        if u16::from(component.z) + u16::from(placement_depth) > 24 {
            return Err(Error::ExhaustedWorld);
        }
        for &(i, parent) in &tree {
            let device = &devices[i];
            let position = if let Some(old) = known.get(device.id.as_str()) {
                let mut old = (*old).clone();
                old.label.clone_from(&device.label);
                old.min_zoom = minimum_zoom(device.importance);
                old
            } else if anchor.is_none() {
                let (x, y) = fresh.as_ref().unwrap().1[&i];
                Position {
                    id: device.id.clone(),
                    label: device.label.clone(),
                    x,
                    y,
                    min_zoom: minimum_zoom(device.importance),
                    parent_id: parent.map(|p| devices[p].id.clone()),
                    component_id: component_id.clone(),
                    component,
                    placement_depth,
                }
            } else {
                let parent_position = parent
                    .and_then(|p| positions[p].as_ref())
                    .or(anchor)
                    .expect("component anchor");
                let (x, y, depth) = slots
                    .get_mut(&parent_position.component)
                    .expect("persisted component")
                    .allocate(parent_position)?;
                Position {
                    id: device.id.clone(),
                    label: device.label.clone(),
                    x,
                    y,
                    min_zoom: minimum_zoom(device.importance),
                    parent_id: Some(parent_position.id.clone()),
                    component_id: parent_position.component_id.clone(),
                    component: parent_position.component,
                    placement_depth: depth,
                }
            };
            positions[i] = Some(position);
        }
    }
    Ok(positions
        .into_iter()
        .map(|p| p.expect("every device visited"))
        .collect())
}

/// Deterministically place a secondary topology layer (such as external egress
/// ASNs/IXPs/SaaS targets or cloud overlays) in quadtree cells strictly
/// disjoint from `base_positions`. Previously placed layer nodes retain their
/// coordinates unless their egress edges are obstructed by internal nodes or
/// edges and a strictly cleaner perimeter cell exists; fresh layer nodes are
/// laid out by ELK in reserved cells outside all internal components,
/// guaranteeing zero coordinate or Morton-code overlap.
pub fn reconcile_layer(
    base_positions: &[Position],
    base_edges: &[BaseEdge],
    mut layer_devices: Vec<Device>,
    layer_relations: &[Relation],
    previous_layer: &[Position],
) -> Result<Vec<Position>, Error> {
    if layer_devices.is_empty() {
        return Ok(Vec::new());
    }
    layer_devices.sort_unstable_by(|a, b| a.id.cmp(&b.id));
    let base_ids: HashSet<&str> = base_positions.iter().map(|p| p.id.as_str()).collect();
    for device in &layer_devices {
        if base_ids.contains(device.id.as_str()) {
            return Err(Error::DuplicateIdentity(device.id.clone()));
        }
    }
    let index = device_index(&layer_devices)?;

    // Build intra-layer adjacency only; cross-layer anchor edges connect to
    // base_positions and must not merge layer cells into internal cells.
    let mut edges = vec![Vec::new(); layer_devices.len()];
    let mut anchored = HashSet::<usize>::new();
    let mut gateways = HashSet::new();
    for relation in layer_relations {
        match (
            index.get(relation.source.as_str()).copied(),
            index.get(relation.target.as_str()).copied(),
        ) {
            (Some(source), Some(target)) if source != target => {
                edges[source].push(target);
                edges[target].push(source);
            }
            (Some(layer_idx), None) if base_ids.contains(relation.target.as_str()) => {
                anchored.insert(layer_idx);
                gateways.insert(relation.target.as_str());
            }
            (None, Some(layer_idx)) if base_ids.contains(relation.source.as_str()) => {
                anchored.insert(layer_idx);
                gateways.insert(relation.source.as_str());
            }
            _ => {}
        }
    }
    for neighbours in &mut edges {
        neighbours.sort_unstable();
        neighbours.dedup();
    }

    // Reserve every cell already occupied by base_positions AND previous_layer.
    let mut combined_previous = Vec::with_capacity(base_positions.len() + previous_layer.len());
    combined_previous.extend(base_positions.iter().cloned());
    combined_previous.extend(previous_layer.iter().cloned());
    let _ = previous_index(&combined_previous)?;
    let mut cells = ComponentCells::new(&combined_previous)?;
    let mut known = previous_index(previous_layer)?;
    let mut slots = ComponentSlots::from_previous(previous_layer);

    // Promote directly-anchored layer vertices to root priority during forest construction.
    let mut rooted_devices = layer_devices.clone();
    for &idx in &anchored {
        if rooted_devices[idx].importance > 0 {
            rooted_devices[idx].importance = 0;
        }
    }
    let single_gateway = (gateways.len() == 1)
        .then(|| {
            base_positions
                .iter()
                .find(|p| gateways.contains(p.id.as_str()))
        })
        .flatten();
    let obstacles = single_gateway
        .map(|gateway| EgressObstacles::new(&gateway.id, base_positions, base_edges))
        .unwrap_or_default();

    let mut trees = forest(&rooted_devices, &edges, &known);
    let mut relocated_fresh = None;
    if let Some(gateway) = single_gateway
        && !known.is_empty()
        && gateway.component.z + 2 <= 12
    {
        let current_targets: Vec<(u32, u32)> = anchored
            .iter()
            .filter_map(|idx| known.get(layer_devices[*idx].id.as_str()))
            .map(|p| (p.x, p.y))
            .collect();
        if !current_targets.is_empty() {
            let (current_score, _) =
                score_egress_targets(gateway, &obstacles, &current_targets, EgressScore::WORST);
            if current_score > EgressScore::CLEAR {
                let retained_previous: Vec<Position> = base_positions
                    .iter()
                    .chain(
                        previous_layer
                            .iter()
                            .filter(|p| !index.contains_key(p.id.as_str())),
                    )
                    .cloned()
                    .collect();
                let relocate_cells = ComponentCells::new(&retained_previous)?;
                let fresh_forest = forest(&rooted_devices, &edges, &HashMap::new());
                let all_tree: Vec<_> = fresh_forest.iter().flatten().copied().collect();
                let drawing = compose_elk(&all_tree)?;
                let finest = crate::elk_hierarchy::finest_cell(&drawing, all_tree.len())?;
                let anchored_indices: Vec<usize> = all_tree
                    .iter()
                    .filter(|(i, _)| anchored.contains(i))
                    .map(|(i, _)| *i)
                    .collect();
                let depth_targets = egress_depth_targets(
                    &drawing,
                    all_tree.len(),
                    gateway.component.z,
                    finest,
                    &anchored_indices,
                )?;
                if let Some((best_cell, best_score)) =
                    relocate_cells.egress_cell(gateway, &obstacles, &depth_targets)
                    && best_score < current_score
                {
                    let geometry =
                        crate::elk_hierarchy::project(&drawing, best_cell, all_tree.len())?;
                    known.clear();
                    trees = fresh_forest;
                    relocated_fresh = Some((
                        best_cell,
                        geometry,
                        depth_for(all_tree.len().saturating_mul(4)),
                    ));
                }
            }
        }
    }

    let fresh_tree: Vec<_> = if relocated_fresh.is_some() {
        Vec::new()
    } else {
        trees
            .iter()
            .filter(|tree| {
                !tree
                    .iter()
                    .any(|(i, _)| known.contains_key(layer_devices[*i].id.as_str()))
            })
            .flatten()
            .copied()
            .collect()
    };
    let component_depth = combined_previous
        .iter()
        .map(|p| p.component.z)
        .min()
        .unwrap_or(1)
        .max(1);
    let mut positions: Vec<Option<Position>> = vec![None; layer_devices.len()];

    let fresh = if let Some(relocated) = relocated_fresh {
        Some(relocated)
    } else if fresh_tree.is_empty() {
        None
    } else {
        let drawing = compose_elk(&fresh_tree)?;
        let finest = crate::elk_hierarchy::finest_cell(&drawing, fresh_tree.len())?;
        let seed_id = format!("layer:{}", layer_devices[fresh_tree[0].0].id);
        let nearby = if let Some(gateway) = single_gateway
            && gateway.component.z + 2 <= finest
        {
            let anchored_indices: Vec<usize> = fresh_tree
                .iter()
                .filter(|(i, _)| anchored.contains(i))
                .map(|(i, _)| *i)
                .collect();
            let depth_targets = egress_depth_targets(
                &drawing,
                fresh_tree.len(),
                gateway.component.z,
                finest,
                &anchored_indices,
            )?;
            cells
                .egress_cell(gateway, &obstacles, &depth_targets)
                .map(|(cell, _)| cell)
        } else {
            None
        };
        let component = match nearby {
            Some(cell) => cell,
            None => cells.reserve(&seed_id, component_depth, finest)?,
        };
        let geometry = crate::elk_hierarchy::project(&drawing, component, fresh_tree.len())?;
        Some((
            component,
            geometry,
            depth_for(fresh_tree.len().saturating_mul(4)),
        ))
    };

    let retained_components: HashMap<&str, Cell> = previous_layer
        .iter()
        .filter(|p| known.contains_key(p.id.as_str()) || !index.contains_key(p.id.as_str()))
        .map(|p| (p.component_id.as_str(), p.component))
        .collect();

    for tree in trees {
        let anchor = tree
            .iter()
            .find_map(|(i, _)| known.get(layer_devices[*i].id.as_str()).copied());
        let root = tree[0].0;
        let component = anchor.map_or_else(|| fresh.as_ref().unwrap().0, |p| p.component);
        let component_id = anchor.map_or_else(
            || {
                let id = format!("ext:{}", layer_devices[root].id);
                match retained_components.get(id.as_str()) {
                    Some(cell) if *cell != component => {
                        format!("{id}@{}/{}/{}", component.z, component.x, component.y)
                    }
                    _ => id,
                }
            },
            |p| p.component_id.clone(),
        );
        let placement_depth =
            anchor.map_or_else(|| fresh.as_ref().unwrap().2, |p| p.placement_depth);
        if u16::from(component.z) + u16::from(placement_depth) > 24 {
            return Err(Error::ExhaustedWorld);
        }
        for &(i, parent) in &tree {
            let device = &layer_devices[i];
            let position = if let Some(old) = known.get(device.id.as_str()) {
                let mut old = (*old).clone();
                old.label.clone_from(&device.label);
                old.min_zoom = minimum_zoom(device.importance);
                old
            } else if anchor.is_none() {
                let (x, y) = fresh.as_ref().unwrap().1[&i];
                Position {
                    id: device.id.clone(),
                    label: device.label.clone(),
                    x,
                    y,
                    min_zoom: minimum_zoom(device.importance),
                    parent_id: parent.map(|p| layer_devices[p].id.clone()),
                    component_id: component_id.clone(),
                    component,
                    placement_depth,
                }
            } else {
                let parent_position = parent
                    .and_then(|p| positions[p].as_ref())
                    .or(anchor)
                    .expect("layer component anchor");
                let (x, y, depth) = slots
                    .get_mut(&parent_position.component)
                    .expect("persisted layer component")
                    .allocate(parent_position)?;
                Position {
                    id: device.id.clone(),
                    label: device.label.clone(),
                    x,
                    y,
                    min_zoom: minimum_zoom(device.importance),
                    parent_id: Some(parent_position.id.clone()),
                    component_id: parent_position.component_id.clone(),
                    component: parent_position.component,
                    placement_depth: depth,
                }
            };
            positions[i] = Some(position);
        }
    }

    Ok(positions
        .into_iter()
        .map(|p| p.expect("every layer device visited"))
        .collect())
}

fn device_index(devices: &[Device]) -> Result<HashMap<&str, usize>, Error> {
    let mut index = HashMap::with_capacity(devices.len());
    for (i, device) in devices.iter().enumerate() {
        if device.id.is_empty() || device.label.len() > 256 || device.importance > 2 {
            return Err(Error::InvalidIdentity);
        }
        if index.insert(device.id.as_str(), i).is_some() {
            return Err(Error::DuplicateIdentity(device.id.clone()));
        }
    }
    Ok(index)
}

fn adjacency(
    index: &HashMap<&str, usize>,
    relations: &[Relation],
    count: usize,
) -> Result<Vec<Vec<usize>>, Error> {
    let mut edges = vec![Vec::new(); count];
    for relation in relations {
        let source = *index
            .get(relation.source.as_str())
            .ok_or_else(|| Error::MissingEndpoint(relation.source.clone()))?;
        let target = *index
            .get(relation.target.as_str())
            .ok_or_else(|| Error::MissingEndpoint(relation.target.clone()))?;
        if source != target {
            edges[source].push(target);
            edges[target].push(source);
        }
    }
    for neighbours in &mut edges {
        neighbours.sort_unstable();
        neighbours.dedup();
    }
    Ok(edges)
}

fn previous_index(previous: &[Position]) -> Result<HashMap<&str, &Position>, Error> {
    let mut index = HashMap::with_capacity(previous.len());
    let mut points = HashSet::with_capacity(previous.len());
    let mut components = HashMap::new();
    for position in previous {
        let valid_cell = Cell::new(
            position.component.z,
            position.component.x,
            position.component.y,
        )
        .is_ok();
        if !valid_cell
            || position.component.z > 12
            || !position.component.contains(position.x, position.y)
            || u16::from(position.component.z) + u16::from(position.placement_depth) > 24
            || !points.insert(point_key(position.x, position.y))
        {
            return Err(Error::InvalidPosition(position.id.clone()));
        }
        // Independent semantic components can share a composed reservation;
        // one semantic component must still resolve to exactly one cell.
        if let Some(old) = components.insert(position.component_id.as_str(), position.component)
            && old != position.component
        {
            return Err(Error::InvalidPosition(position.id.clone()));
        }
        if index.insert(position.id.as_str(), position).is_some() {
            return Err(Error::DuplicateIdentity(position.id.clone()));
        }
    }
    Ok(index)
}

/// Multi-source traversal starts from persisted members; freshly connected nodes
/// attach to the nearest existing tree without rewriting its parent bindings.
fn forest(
    devices: &[Device],
    edges: &[Vec<usize>],
    known: &HashMap<&str, &Position>,
) -> Vec<Vec<(usize, Option<usize>)>> {
    let mut visited = vec![false; devices.len()];
    let mut roots: Vec<usize> = (0..devices.len()).collect();
    roots.sort_unstable_by_key(|&i| (devices[i].importance, std::cmp::Reverse(edges[i].len()), i));
    let mut output = Vec::new();
    for root in roots {
        if visited[root] {
            continue;
        }
        let mut members = Vec::new();
        let mut pending = vec![root];
        visited[root] = true;
        while let Some(i) = pending.pop() {
            members.push(i);
            for &next in edges[i].iter().rev() {
                if !visited[next] {
                    visited[next] = true;
                    pending.push(next);
                }
            }
        }
        let mut queue: VecDeque<_> = members
            .iter()
            .copied()
            .filter(|&i| known.contains_key(devices[i].id.as_str()))
            .map(|i| (i, None))
            .collect();
        let fresh = queue.is_empty();
        if queue.is_empty() {
            queue.push_back((root, None));
        }
        let mut assigned: HashSet<usize> = queue.iter().map(|(i, _)| *i).collect();
        let mut tree = Vec::with_capacity(members.len());
        while let Some((i, parent)) = queue.pop_front() {
            tree.push((i, parent));
            for &next in &edges[i] {
                if assigned.insert(next) {
                    queue.push_back((next, Some(i)));
                }
            }
        }
        // Select parents by breadth first distance, then pack each complete
        // subtree together. Breadth-first packing would strand infrastructure
        // at one end of the world and put its endpoint members far away.
        if fresh {
            let mut children = HashMap::<usize, Vec<usize>>::new();
            for &(i, parent) in &tree {
                if let Some(parent) = parent {
                    children.entry(parent).or_default().push(i);
                }
            }
            tree.clear();
            let mut pending = vec![(root, None)];
            while let Some((i, parent)) = pending.pop() {
                tree.push((i, parent));
                if let Some(children) = children.get(&i) {
                    pending.extend(children.iter().rev().map(|&child| (child, Some(i))));
                }
            }
        }
        output.push(tree);
    }
    output
}

/// Morton order keeps each parent's additions in nearby vacant cells. A cursor
/// per parent avoids repeatedly scanning an already-filled fanout. Refining a
/// full grid changes only the allocation resolution, never an existing point.
struct ComponentSlots {
    component: Cell,
    depth: u8,
    points: Vec<(u32, u32)>,
    occupied: BTreeSet<u64>,
    cursors: HashMap<String, u64>,
}

impl ComponentSlots {
    fn from_previous(previous: &[Position]) -> HashMap<Cell, Self> {
        let mut depths = HashMap::<Cell, u8>::new();
        for p in previous {
            depths
                .entry(p.component)
                .and_modify(|d| *d = (*d).max(p.placement_depth))
                .or_insert(p.placement_depth);
        }
        let mut slots: HashMap<Cell, Self> = depths
            .into_iter()
            .map(|(component, depth)| {
                (
                    component,
                    Self {
                        component,
                        depth,
                        points: Vec::new(),
                        occupied: BTreeSet::new(),
                        cursors: HashMap::new(),
                    },
                )
            })
            .collect();
        for p in previous {
            let slot = slots.get_mut(&p.component).expect("known component");
            slot.occupied.insert(slot.index(p.x, p.y));
            slot.points.push((p.x, p.y));
        }
        slots
    }

    fn index(&self, x: u32, y: u32) -> u64 {
        let (left, top) = self.component.origin();
        let shift = 24 - self.component.z - self.depth;
        morton_index((x - left) >> shift, (y - top) >> shift)
    }

    fn allocate(&mut self, parent: &Position) -> Result<(u32, u32, u8), Error> {
        while self.occupied.len() as u64 == 1u64 << (2 * self.depth) {
            if self.component.z + self.depth == 24 {
                return Err(Error::ExhaustedWorld);
            }
            self.depth += 1;
            self.occupied = self.points.iter().map(|&(x, y)| self.index(x, y)).collect();
            self.cursors.clear();
        }
        let capacity = 1u64 << (2 * self.depth);
        let start = self
            .cursors
            .get(&parent.id)
            .copied()
            .unwrap_or_else(|| self.index(parent.x, parent.y) + 1)
            % capacity;
        let mut candidate = start;
        for &used in self.occupied.range(start..) {
            if used > candidate {
                break;
            }
            candidate += 1;
        }
        if candidate == capacity {
            candidate = 0;
            for &used in self.occupied.range(..start) {
                if used > candidate {
                    break;
                }
                candidate += 1;
            }
        }
        self.occupied.insert(candidate);
        self.cursors.insert(parent.id.clone(), candidate + 1);
        let (x, y) = morton_point(self.component, self.depth, candidate);
        self.points.push((x, y));
        Ok((x, y, self.depth))
    }
}

#[derive(Default)]
struct ComponentCells {
    leaves: HashSet<Cell>,
    prefixes: HashSet<Cell>,
    occupied_area: u64,
}

impl ComponentCells {
    fn new(previous: &[Position]) -> Result<Self, Error> {
        let mut result = Self::default();
        for position in previous {
            let cell = position.component;
            if result.leaves.contains(&cell) {
                continue;
            }
            if result.prefixes.contains(&cell)
                || (0..cell.z).any(|z| result.leaves.contains(&cell.ancestor(z)))
            {
                return Err(Error::InvalidPosition(position.id.clone()));
            }
            result.insert(cell);
        }
        Ok(result)
    }

    fn insert(&mut self, cell: Cell) {
        if self.leaves.insert(cell) {
            self.occupied_area += 1u64 << (24 - 2 * cell.z);
            for z in 0..=cell.z {
                self.prefixes.insert(cell.ancestor(z));
            }
        }
    }

    fn egress_cell(
        &self,
        gateway: &Position,
        obstacles: &EgressObstacles,
        depth_targets: &[DepthTargets],
    ) -> Option<(Cell, EgressScore)> {
        let mut best: Option<(EgressScore, u8, f64, Cell)> = None;
        for (offset, targets) in depth_targets {
            if targets.is_empty() {
                continue;
            }
            if best.is_some_and(|(score, ..)| score == EgressScore::CLEAR) {
                break;
            }
            let z = gateway.component.z + offset;
            let scale = 1u32 << offset;
            let x = gateway.component.x * scale;
            let y = gateway.component.y * scale;
            for i in 0..scale {
                for (cx, cy) in [
                    (x + i, y.wrapping_sub(1)),
                    (x + i, y + scale),
                    (x.wrapping_sub(1), y + i),
                    (x + scale, y + i),
                ] {
                    let Ok(cell) = Cell::new(z, cx, cy) else {
                        continue;
                    };
                    if self.prefixes.contains(&cell)
                        || (0..=z).any(|d| self.leaves.contains(&cell.ancestor(d)))
                    {
                        continue;
                    }
                    let (left, top) = cell.origin();
                    let world_targets: Vec<_> = targets
                        .iter()
                        .map(|&(ox, oy)| (left + ox, top + oy))
                        .collect();
                    let bound = best.map_or(EgressScore::WORST, |(score, ..)| score);
                    let (score, length) =
                        score_egress_targets(gateway, obstacles, &world_targets, bound);
                    if score > bound {
                        continue;
                    }
                    let better = match best {
                        None => true,
                        Some((best_score, best_z, best_len, best_cell)) => (score, z)
                            .cmp(&(best_score, best_z))
                            .then_with(|| length.total_cmp(&best_len))
                            .then_with(|| cell.cmp(&best_cell))
                            .is_lt(),
                    };
                    if better {
                        best = Some((score, z, length, cell));
                    }
                }
            }
        }
        best.map(|(score, _, _, cell)| (cell, score))
    }

    fn reserve(&mut self, id: &str, initial_depth: u8, finest: u8) -> Result<Cell, Error> {
        let seed = hash(id);
        let finest = finest.min(12);
        if initial_depth <= finest
            && let Some(cell) = self.find(seed, initial_depth, finest, true)
        {
            self.insert(cell);
            return Ok(cell);
        }
        for z in (0..=finest).rev() {
            if let Some(cell) = self.find(seed, z, z, false) {
                self.insert(cell);
                return Ok(cell);
            }
        }
        Err(Error::ExhaustedWorld)
    }

    fn find(&self, seed: u64, from: u8, to: u8, area_limited: bool) -> Option<Cell> {
        let total = 1u64 << 24;
        for z in from..=to {
            let count = 1u64 << (2 * z);
            if area_limited && total / count > (total - self.occupied_area) / 4 {
                continue;
            }
            let samples = if area_limited { count.min(128) } else { count };
            for offset in 0..samples {
                let (x, y) = morton_xy(seed.wrapping_add(offset) % count);
                let cell = Cell { z, x, y };
                if !self.prefixes.contains(&cell)
                    && !(0..=z).any(|ancestor| self.leaves.contains(&cell.ancestor(ancestor)))
                {
                    return Some(cell);
                }
            }
        }
        None
    }
}

fn minimum_zoom(importance: u8) -> u8 {
    [0, 4, 8][usize::from(importance)]
}

fn depth_for(count: usize) -> u8 {
    let mut depth = 0;
    let mut capacity = 1usize;
    while capacity < count {
        depth += 1;
        capacity = capacity.saturating_mul(4);
    }
    depth
}

fn morton_xy(mut value: u64) -> (u32, u32) {
    let (mut x, mut y) = (0, 0);
    for bit in 0..24 {
        x |= (value as u32 & 1) << bit;
        value >>= 1;
        y |= (value as u32 & 1) << bit;
        value >>= 1;
    }
    (x, y)
}

pub(crate) fn morton_index(x: u32, y: u32) -> u64 {
    let mut index = 0;
    for bit in 0..24 {
        index |= (u64::from(x >> bit) & 1) << (2 * bit);
        index |= (u64::from(y >> bit) & 1) << (2 * bit + 1);
    }
    index
}

fn morton_point(component: Cell, depth: u8, slot: u64) -> (u32, u32) {
    let (x, y) = morton_xy(slot);
    let step = component.width() >> depth;
    let (left, top) = component.origin();
    (left + x * step + step / 2, top + y * step + step / 2)
}

fn point_key(x: u32, y: u32) -> u64 {
    (u64::from(x) << 32) | u64::from(y)
}

fn hash(id: &str) -> u64 {
    let digest = Sha256::digest(id.as_bytes());
    u64::from_be_bytes(digest[..8].try_into().expect("eight hash bytes"))
}

fn compose_elk(tree: &[(usize, Option<usize>)]) -> Result<crate::elk_hierarchy::Drawing, Error> {
    // QuickJS permits 8 MiB of stack; BEAM dirty schedulers provide much
    // less. Keep the runtime's entire lifetime on a stack with headroom.
    std::thread::scope(|scope| {
        std::thread::Builder::new()
            .stack_size(16 * 1024 * 1024)
            .spawn_scoped(scope, || {
                let elk = crate::elk::Elk::new()?;
                crate::elk_hierarchy::compose(tree, &elk)
            })
            .map_err(|_| Error::LayoutUnavailable)?
            .join()
            .map_err(|_| Error::LayoutUnavailable)?
    })
}

type DepthTargets = (u8, Vec<(u32, u32)>);

fn egress_depth_targets(
    drawing: &crate::elk_hierarchy::Drawing,
    tree_len: usize,
    gateway_z: u8,
    finest: u8,
    anchored_indices: &[usize],
) -> Result<Vec<DepthTargets>, Error> {
    if anchored_indices.is_empty() {
        return Ok(Vec::new());
    }
    let max_depth = finest.min(12);
    let mut result = Vec::with_capacity(2);
    for offset in [2u8, 3u8] {
        let z = gateway_z.saturating_add(offset);
        if z <= max_depth {
            let offsets = crate::elk_hierarchy::project(drawing, Cell::new(z, 0, 0)?, tree_len)?;
            let targets: Vec<_> = anchored_indices.iter().map(|i| offsets[i]).collect();
            result.push((offset, targets));
        }
    }
    Ok(result)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct EgressScore {
    physical_crossings: usize,
    total_crossings: usize,
    blocked_nodes: usize,
}

impl EgressScore {
    const CLEAR: Self = Self {
        physical_crossings: 0,
        total_crossings: 0,
        blocked_nodes: 0,
    };
    const WORST: Self = Self {
        physical_crossings: usize::MAX,
        total_crossings: usize::MAX,
        blocked_nodes: usize::MAX,
    };
}

#[derive(Clone, Copy)]
struct ObstacleSegment {
    a: (i64, i64),
    b: (i64, i64),
    physical: bool,
}

#[derive(Default)]
struct EgressObstacles {
    segments: Vec<ObstacleSegment>,
    nodes: Vec<(i64, i64)>,
}

impl EgressObstacles {
    fn new(gateway_id: &str, base_positions: &[Position], base_edges: &[BaseEdge]) -> Self {
        Self {
            segments: obstacle_segments(gateway_id, base_positions, base_edges),
            nodes: base_positions
                .iter()
                .filter(|p| p.id != gateway_id)
                .map(|p| (i64::from(p.x), i64::from(p.y)))
                .collect(),
        }
    }
}

fn obstacle_segments(
    gateway_id: &str,
    base_positions: &[Position],
    base_edges: &[BaseEdge],
) -> Vec<ObstacleSegment> {
    if base_edges.is_empty() {
        return Vec::new();
    }
    let pos_by_id: HashMap<&str, (i64, i64)> = base_positions
        .iter()
        .map(|p| (p.id.as_str(), (i64::from(p.x), i64::from(p.y))))
        .collect();
    base_edges
        .iter()
        .filter_map(|edge| {
            if edge.source == gateway_id || edge.target == gateway_id {
                return None;
            }
            let a = *pos_by_id.get(edge.source.as_str())?;
            let b = *pos_by_id.get(edge.target.as_str())?;
            if a == b {
                return None;
            }
            Some(ObstacleSegment {
                a,
                b,
                physical: edge.physical,
            })
        })
        .collect()
}

fn orient(a: (i64, i64), b: (i64, i64), c: (i64, i64)) -> i8 {
    let cross = i128::from(b.0 - a.0) * i128::from(c.1 - a.1)
        - i128::from(b.1 - a.1) * i128::from(c.0 - a.0);
    match cross.cmp(&0) {
        std::cmp::Ordering::Less => -1,
        std::cmp::Ordering::Equal => 0,
        std::cmp::Ordering::Greater => 1,
    }
}

fn on_segment(a: (i64, i64), b: (i64, i64), p: (i64, i64)) -> bool {
    p.0 >= a.0.min(b.0) && p.0 <= a.0.max(b.0) && p.1 >= a.1.min(b.1) && p.1 <= a.1.max(b.1)
}

fn segments_intersect(a: (i64, i64), b: (i64, i64), c: (i64, i64), d: (i64, i64)) -> bool {
    if a.0.max(b.0) < c.0.min(d.0)
        || c.0.max(d.0) < a.0.min(b.0)
        || a.1.max(b.1) < c.1.min(d.1)
        || c.1.max(d.1) < a.1.min(b.1)
    {
        return false;
    }
    let o1 = orient(a, b, c);
    let o2 = orient(a, b, d);
    let o3 = orient(c, d, a);
    let o4 = orient(c, d, b);
    (o1 != o2 && o3 != o4)
        || (o1 == 0 && on_segment(a, b, c))
        || (o2 == 0 && on_segment(a, b, d))
        || (o3 == 0 && on_segment(c, d, a))
        || (o4 == 0 && on_segment(c, d, b))
}

fn score_egress_targets(
    gateway: &Position,
    obstacles: &EgressObstacles,
    targets: &[(u32, u32)],
    bound: EgressScore,
) -> (EgressScore, f64) {
    let gw = (i64::from(gateway.x), i64::from(gateway.y));
    let clearance = i128::from((gateway.component.width() / 96).max(1));
    let clearance2 = clearance * clearance;
    let mut score = EgressScore::CLEAR;
    let mut total_length = 0.0_f64;

    for &(tx, ty) in targets {
        let target = (i64::from(tx), i64::from(ty));
        let dx = target.0 - gw.0;
        let dy = target.1 - gw.1;
        let length2 = i128::from(dx) * i128::from(dx) + i128::from(dy) * i128::from(dy);
        total_length += (length2 as f64).sqrt();
        if length2 == 0 {
            continue;
        }
        for seg in &obstacles.segments {
            if segments_intersect(gw, target, seg.a, seg.b) {
                score.total_crossings += 1;
                if seg.physical {
                    score.physical_crossings += 1;
                }
                if score > bound {
                    return (score, total_length);
                }
            }
        }
        let threshold = clearance2 * length2;
        for &(x, y) in &obstacles.nodes {
            let px = i128::from(x - gw.0);
            let py = i128::from(y - gw.1);
            let along = px * i128::from(dx) + py * i128::from(dy);
            if along > 0 && along < length2 {
                let cross = px * i128::from(dy) - py * i128::from(dx);
                if cross * cross <= threshold {
                    score.blocked_nodes += 1;
                    if score > bound {
                        return (score, total_length);
                    }
                }
            }
        }
    }

    (score, total_length)
}
