use std::collections::{BTreeMap, BTreeSet};

use dgraph_topology::{CanonicalDevice, CanonicalEdge, NeighbourhoodEdge, TopologyView};
use serviceradar_topology_atlas::{Budget, Cell, DetailScope, Device, TopologyClass};

use crate::bindings::{Binding, Side};
use crate::model::{Builder, InventoryRow, PositionRow, RelationRow, SourceGraph};

fn device(id: &str) -> Device {
    Device {
        id: id.into(),
        label: id.into(),
        importance: 2,
    }
}

fn edge(source: &str, target: &str, interface: i32, rate: i64) -> CanonicalEdge {
    CanonicalEdge::new(
        source.into(),
        target.into(),
        rate,
        rate,
        rate,
        rate,
        10_000_000,
        true,
        "LLDP".into(),
        "direct-physical".into(),
        "high".into(),
        interface,
        "ethernet-a".into(),
        8,
        "ethernet-b".into(),
        "synthetic-link".into(),
        "synthetic-mutation".into(),
    )
}

fn graph(ids: &[&str], interface: i32, rate: i64) -> SourceGraph {
    let devices = ids.iter().map(|id| (id.to_string(), device(id))).collect();
    let relations = if ids.len() >= 2 {
        let row = RelationRow::canonical(edge(ids[0], ids[1], interface, rate));
        BTreeMap::from([(row.relation_id.clone(), row)])
    } else {
        BTreeMap::new()
    };
    SourceGraph {
        devices,
        relations,
        external_devices: BTreeMap::new(),
        external_relations: BTreeMap::new(),
        egress_truncated: false,
        invalid_egress: Default::default(),
        egress_claims: Default::default(),
        raw_links: u64::from(ids.len() >= 2),
        learned_ports: Default::default(),
    }
}

fn imported(candidate: &crate::model::Candidate) -> Builder {
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    for rows in candidate.positions.chunks(500) {
        builder.add_positions(rows.to_vec()).unwrap();
    }
    for rows in candidate.relations.chunks(500) {
        builder.add_relations(rows.to_vec()).unwrap();
    }
    builder
}

#[test]
fn parent_tree_changes_require_a_new_layout_but_observation_updates_do_not() {
    let ids = [
        "sr:root.example.test",
        "sr:access.example.test",
        "sr:leaf.example.test",
    ];
    let first = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(graph(&ids, 3, 100))
        .unwrap();
    let mut observed = graph(&ids, 3, 0);
    observed
        .relations
        .values_mut()
        .for_each(|row| row.last_seen = Some("2031-01-01T00:00:00Z".into()));
    assert!(imported(&first).reconcile(observed).is_ok());

    for survivor in &ids[..2] {
        assert_eq!(
            imported(&first)
                .reconcile(graph(&[survivor], 3, 0))
                .err()
                .as_deref(),
            Some("layout_tree_changed"),
            "removing either endpoint changes the accepted parent tree"
        );
    }

    assert_eq!(
        imported(&first)
            .reconcile(graph(&[ids[0], ids[2], ids[1]], 3, 0))
            .err()
            .as_deref(),
        Some("layout_tree_changed"),
        "a new forest cannot reuse the old drawing"
    );
    let rebuilt = Builder::new("synthetic-replacement".into(), 16)
        .unwrap()
        .reconcile(graph(&[ids[0], ids[2], ids[1]], 3, 0))
        .unwrap();
    let leaf = rebuilt
        .positions
        .iter()
        .find(|p| p.device_id == ids[2])
        .unwrap();
    let root = rebuilt
        .positions
        .iter()
        .find(|p| p.device_id == ids[0])
        .unwrap();
    assert!(leaf.parent_id.as_deref() == Some(ids[0]) || root.parent_id.as_deref() == Some(ids[2]));
    assert!(imported(&rebuilt)
        .reconcile(graph(&[ids[0], ids[2], ids[1]], 3, 0))
        .is_ok());
}

#[test]
fn observation_times_do_not_shuffle_equally_trusted_tree_edges() {
    let ids = [
        "sr:a.example.test",
        "sr:b.example.test",
        "sr:c.example.test",
    ];
    let triangle = |seen: &str| {
        let mut source = graph(&ids, 3, 0);
        source.raw_links = 3;
        for (left, right) in [(0, 2), (1, 2)] {
            let mut row = RelationRow::canonical(edge(ids[left], ids[right], 3, 0));
            row.relation_id = format!("synthetic-{left}-{right}");
            row.last_seen = Some("2031-01-01T00:00:00Z".into());
            source.relations.insert(row.relation_id.clone(), row);
        }
        source
            .relations
            .values_mut()
            .find(|row| row.source_id == ids[0] && row.target_id == ids[1])
            .unwrap()
            .last_seen = Some(seen.into());
        source
    };
    let first = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(triangle("2030-01-01T00:00:00Z"))
        .unwrap();
    let refreshed = imported(&first)
        .reconcile(triangle("2032-01-01T00:00:00Z"))
        .unwrap();
    assert!(refreshed.deltas.update_positions.is_empty());
    assert_eq!(
        first
            .world
            .geometry
            .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
            .unwrap()
            .revision,
        refreshed
            .world
            .geometry
            .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
            .unwrap()
            .revision
    );
}

#[test]
fn publication_preserves_reservations_and_exports_only_real_deltas() {
    let ids = [
        "sr:host0001.example.com",
        "sr:host0002.example.com",
        "sr:host0003.example.com",
    ];
    let first = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(graph(&ids, 3, 100))
        .unwrap();
    assert_eq!(first.world.info.node_count, 3);
    assert_eq!(first.deltas.insert_positions.len(), 3);
    let locations: BTreeMap<_, _> = first
        .positions
        .iter()
        .map(|p| (p.device_id.clone(), (p.x, p.y)))
        .collect();

    let unchanged = imported(&first).reconcile(graph(&ids, 3, 0)).unwrap();
    assert_eq!(
        first.source_digest, unchanged.source_digest,
        "rates must not publish another generation"
    );
    assert!(unchanged.deltas.insert_positions.is_empty());
    assert!(unchanged.deltas.upsert_relations.is_empty());
    assert_eq!(
        first
            .world
            .geometry
            .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
            .unwrap()
            .revision,
        unchanged
            .world
            .geometry
            .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
            .unwrap()
            .revision
    );

    let mut builder = imported(&unchanged);
    builder
        .add_inventory(vec![InventoryRow {
            id: ids[0].into(),
            label: "Synthetic router".into(),
            importance: 0,
        }])
        .unwrap();
    let changed = builder.reconcile(graph(&ids[..2], 4, 0)).unwrap();
    assert_ne!(first.source_digest, changed.source_digest);
    assert_eq!(changed.deltas.update_positions.len(), 1);
    assert_eq!(changed.deltas.update_positions[0].device_id, ids[0]);
    assert_eq!(changed.deltas.update_positions[0].min_zoom, 0);
    assert_eq!(changed.deltas.deactivate_device_ids, vec![ids[2]]);
    assert_eq!(changed.deltas.upsert_relations.len(), 1);
    assert_eq!(changed.world.info.node_count, 2);
    let active: Vec<_> = changed.positions.iter().filter(|p| p.active).collect();
    assert_eq!(
        changed.world.info.bounds,
        vec![
            vec![
                active.iter().map(|p| p.x).min().unwrap(),
                active.iter().map(|p| p.y).min().unwrap()
            ],
            vec![
                active.iter().map(|p| p.x).max().unwrap(),
                active.iter().map(|p| p.y).max().unwrap()
            ],
        ],
        "Fit bounds exclude inactive reservations"
    );
    assert!(changed.world.geometry.search(ids[2]).is_none());
    for row in &changed.positions {
        assert_eq!((row.x, row.y), locations[&row.device_id]);
    }

    let restored = imported(&changed).reconcile(graph(&ids, 4, 10)).unwrap();
    assert_eq!(restored.deltas.activate_device_ids, vec![ids[2]]);
    assert!(restored.deltas.insert_positions.is_empty());
    for row in &restored.positions {
        assert_eq!((row.x, row.y), locations[&row.device_id]);
    }
    let cold = imported(&restored).finish().unwrap();
    assert_eq!(
        cold.geometry.search(ids[2]),
        restored.world.geometry.search(ids[2])
    );
    assert_eq!(cold.relations, restored.relations);
}

#[test]
fn interface_binding_changes_publish_without_invalidating_geometry() {
    // Source sorts after target: reversing by name would put index3 on the
    // wrong endpoint. Restart and delta export must retain the original sides.
    let ids = ["sr:host0009.example.com", "sr:host0002.example.com"];
    let initial = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(graph(&ids, 3, 0))
        .unwrap();
    let changed = imported(&initial).reconcile(graph(&ids, 19, 5)).unwrap();
    let row = &changed.relations[0];
    assert_eq!(
        (&row.source_id, &row.target_id),
        (&ids[0].to_owned(), &ids[1].to_owned())
    );
    assert_eq!(
        (row.source_if_index, row.target_if_index),
        (Some(19), Some(8))
    );
    assert_eq!(
        (row.source_if_name.as_deref(), row.target_if_name.as_deref()),
        (Some("ethernet-a"), Some("ethernet-b"))
    );
    assert_ne!(initial.source_digest, changed.source_digest);
    assert_eq!(changed.deltas.upsert_relations.len(), 1);
    let root = Cell::new(0, 0, 0).unwrap();
    assert_eq!(
        initial
            .world
            .geometry
            .tile(root, Budget::default())
            .unwrap()
            .revision,
        changed
            .world
            .geometry
            .tile(root, Budget::default())
            .unwrap()
            .revision
    );
}

#[test]
fn rejected_import_is_atomic_and_inactive_points_remain_reserved() {
    let first = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(graph(&["sr:host0001.example.com"], 3, 0))
        .unwrap();
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    let old = first.positions[0].clone();
    let width = 1u32 << (24 - old.component_z);
    let oversized = (0..501)
        .map(|i| PositionRow {
            device_id: format!("sr:host{:04}.example.com", i + 1),
            x: old.component_x * width + i + 1,
            ..old.clone()
        })
        .collect();
    assert!(builder.add_positions(oversized).is_err());
    assert!(builder
        .add_positions(vec![old.clone(), old.clone()])
        .is_err());
    builder
        .add_positions(vec![PositionRow {
            active: false,
            ..old.clone()
        }])
        .unwrap();
    let changed = builder
        .reconcile(graph(&["sr:host0002.example.com"], 3, 0))
        .unwrap();
    assert_eq!(changed.positions.len(), 2);
    let replacement = changed
        .world
        .geometry
        .search("sr:host0002.example.com")
        .unwrap();
    assert_ne!((replacement.x, replacement.y), (old.x, old.y));
    assert!(changed.world.geometry.search(&old.device_id).is_none());
    assert_eq!(
        crate::model::page_range(501, 0, 500).unwrap(),
        (0..500, Some(500))
    );
    assert_eq!(
        crate::model::page_range(501, 500, 500).unwrap(),
        (500..501, None)
    );
    for (cursor, limit) in [(502, 500), (0, 0), (0, 501)] {
        assert!(crate::model::page_range(501, cursor, limit).is_err());
    }
}

fn canonical_device(id: &str, hostname: &str) -> CanonicalDevice {
    serde_json::from_value(serde_json::json!({"device.id": id, "device.hostname": hostname}))
        .unwrap()
}

fn view_edge(
    kind: &str,
    id: &str,
    (source, source_index, source_name): (&str, i32, &str),
    (target, target_index, target_name): (&str, i32, &str),
    class: &str,
    eligible: bool,
) -> NeighbourhoodEdge {
    NeighbourhoodEdge::new(
        kind,
        CanonicalEdge::new(
            source.into(),
            target.into(),
            0,
            0,
            0,
            0,
            10_000_000,
            eligible,
            "lldp".into(),
            class.into(),
            "high".into(),
            source_index,
            source_name.into(),
            target_index,
            target_name.into(),
            id.into(),
            "synthetic-mutation".into(),
        ),
    )
}

#[test]
fn attachment_fan_joins_the_world_tile_without_inflating_degree() {
    let ap = "sr:ap-1.example.test";
    let peer = "sr:peer-1.example.test";
    let endpoint_a = "sr:endpoint-a.example.test";
    let endpoint_b = "sr:endpoint-b.example.test";
    let view = TopologyView::new(
        vec![
            canonical_device(ap, "ap-1"),
            canonical_device(peer, "peer-1"),
            canonical_device(endpoint_a, "endpoint-a"),
            canonical_device(endpoint_b, "endpoint-b"),
        ],
        vec![
            view_edge(
                "CANONICAL_TOPOLOGY",
                "backbone",
                (ap, 5, "ge-0/0/1"),
                (peer, 9, "ge-0/0/9"),
                "direct-physical",
                true,
            ),
            view_edge(
                "ATTACHED_TO",
                "attach-a",
                (ap, 5, "ge-0/0/1"),
                (endpoint_a, 1, "eth0"),
                "direct-physical",
                true,
            ),
            view_edge(
                "INFERRED_TO",
                "attach-b",
                (ap, 5, "ge-0/0/1"),
                (endpoint_b, 2, "eth1"),
                "direct-physical",
                true,
            ),
        ],
    );
    let candidate = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    let tile = candidate
        .world
        .geometry
        .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
        .unwrap();
    assert_eq!(tile.device_count, 4);
    let drawn = tile.edges.iter().map(|edge| edge.count).sum::<u64>() + tile.internal_relations;
    assert_eq!(drawn, 3);
    for id in [ap, peer, endpoint_a, endpoint_b] {
        assert!(candidate.world.geometry.search(id).is_some(), "{id}");
    }
    assert!(candidate
        .relations
        .iter()
        .any(|row| row.relation_id == "attach-a"
            && row.kind == "ATTACHED_TO"
            && !row.telemetry_eligible));
    assert!(candidate
        .relations
        .iter()
        .any(|row| row.relation_id == "attach-b" && !row.telemetry_eligible));
    let backbone = candidate
        .relations
        .iter()
        .position(|row| row.relation_id == "backbone")
        .unwrap();
    assert!(candidate.relations[backbone].telemetry_eligible);
    assert_eq!(candidate.world.interface_degrees[backbone], [1, 1]);
}

#[test]
fn duplicate_physical_evidence_collapses_without_merging_parallel_ports() {
    let a = "sr:a.example.test";
    let b = "sr:b.example.test";
    let c = "sr:c.example.test";
    let positions = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(graph(&[a, b, c], 3, 1))
        .unwrap()
        .positions;
    let rows = vec![
        physical("link-ba", b, a, 9, "ge-0/0/2", 5, "ge-0/0/1"),
        physical("link-names", a, b, 0, "ge-0/0/1", 0, "ge-0/0/2"),
        physical("link-ab", a, b, 5, "ge-0/0/1", 9, "ge-0/0/2"),
        physical("link-index-alias", a, b, 5, "uplink-a", 9, "uplink-b"),
        physical("link-partial-source", a, b, 5, "uplink-a", 0, "uplink-b"),
        physical("link-partial-target", b, a, 9, "uplink-b", 0, "uplink-a"),
        physical("link-parallel", a, b, 6, "ge-0/0/3", 10, "ge-0/0/4"),
        physical("link-shared-parallel", a, b, 5, "ge-0/0/1", 20, "ge-0/0/9"),
        physical("alias-a", a, b, 7, "port-a", 11, "port-b"),
        physical("alias-b", a, b, 8, "port-a", 12, "port-b"),
        physical("alias-unresolved", a, b, 0, "port-a", 0, "port-b"),
        physical("link-unrelated", a, b, 0, "ge-0/0/7", 0, "ge-0/0/8"),
        {
            let mut row = physical("link-shared", a, c, 5, "ge-0/0/1", 1, "eth0");
            row.telemetry_eligible = false;
            row
        },
    ];
    let mut cold = Builder::new("synthetic-layout".into(), 16).unwrap();
    cold.add_positions(positions.clone()).unwrap();
    cold.add_relations(rows.clone()).unwrap();
    let world = cold.finish().unwrap();
    let ids: Vec<_> = world
        .relations
        .iter()
        .map(|row| row.relation_id.as_str())
        .collect();
    assert_eq!(
        ids,
        vec![
            "alias-a",
            "alias-b",
            "alias-unresolved",
            "link-ab",
            "link-parallel",
            "link-shared",
            "link-shared-parallel",
            "link-unrelated"
        ]
    );
    let degree = |id: &str| {
        let index = world
            .relations
            .iter()
            .position(|row| row.relation_id == id)
            .unwrap();
        world.interface_degrees[index]
    };
    assert_eq!(degree("link-ab"), [3, 1]);
    assert_eq!(degree("link-parallel"), [1, 1]);
    assert_eq!(degree("link-shared"), [3, 1]);
    assert_eq!(degree("link-shared-parallel"), [3, 1]);
    assert_eq!(degree("link-unrelated"), [0, 0]);
    let p = world.geometry.search(a).unwrap();
    let tile = world
        .geometry
        .tile(Cell::at_point(16, p.x, p.y).unwrap(), Budget::default())
        .unwrap();
    let selected = world
        .geometry
        .tile_relations(&tile.selection, None, 256)
        .unwrap();
    for id in ["link-ab", "link-parallel", "link-shared-parallel"] {
        assert!(selected.relations.iter().any(|row| row.relation_id == id));
    }
    assert_eq!(
        world
            .relations
            .iter()
            .find(|row| row.relation_id == "link-ab")
            .unwrap()
            .source_if_index,
        Some(5)
    );

    let mut persisted = Builder::new("synthetic-layout".into(), 16).unwrap();
    persisted.add_positions(positions).unwrap();
    persisted
        .add_relations(vec![
            physical("link-ba", b, a, 9, "ge-0/0/2", 5, "ge-0/0/1"),
            physical("link-ab", a, b, 5, "ge-0/0/1", 9, "ge-0/0/2"),
        ])
        .unwrap();
    let mut relations = BTreeMap::new();
    for row in [
        physical("link-ba", b, a, 9, "ge-0/0/2", 5, "ge-0/0/1"),
        physical("link-ab", a, b, 5, "ge-0/0/1", 9, "ge-0/0/2"),
        physical("link-index-alias", a, b, 5, "uplink-a", 9, "uplink-b"),
        physical("link-partial-source", a, b, 5, "uplink-a", 0, "uplink-b"),
        physical("link-partial-target", b, a, 9, "uplink-b", 0, "uplink-a"),
    ] {
        relations.insert(row.relation_id.clone(), row);
    }
    let devices = [a, b, c]
        .into_iter()
        .map(|id| (id.to_owned(), device(id)))
        .collect();
    let raw_links = relations.len() as u64;
    let candidate = persisted
        .reconcile(SourceGraph {
            devices,
            relations,
            external_devices: BTreeMap::new(),
            external_relations: BTreeMap::new(),
            egress_truncated: false,
            invalid_egress: Default::default(),
            egress_claims: Default::default(),
            raw_links,
            learned_ports: Default::default(),
        })
        .unwrap();
    assert_eq!(candidate.relations.len(), 1);
    assert!(candidate.relations[0].telemetry_eligible);
    assert_eq!(
        candidate.deltas.deactivate_relation_ids,
        vec!["link-ba".to_owned()]
    );
    assert_eq!(candidate.world.interface_degrees, vec![[1, 1]]);
}

fn physical(
    id: &str,
    source: &str,
    target: &str,
    source_index: i32,
    source_name: &str,
    target_index: i32,
    target_name: &str,
) -> RelationRow {
    RelationRow::canonical(CanonicalEdge::new(
        source.into(),
        target.into(),
        0,
        0,
        0,
        0,
        10_000_000,
        true,
        "lldp".into(),
        "direct-physical".into(),
        "high".into(),
        source_index,
        source_name.into(),
        target_index,
        target_name.into(),
        id.into(),
        "synthetic-mutation".into(),
    ))
}

#[test]
fn roaming_client_does_not_bridge_access_points() {
    let ids = [
        "sr:alpha.example.test",
        "sr:beta.example.test",
        "sr:tablet.example.test",
    ];
    let association = |ap, id| {
        view_edge(
            "ATTACHED_TO",
            id,
            (ap, 0, "wireless"),
            (ids[2], 0, "radio-a"),
            "endpoint-attachment",
            false,
        )
    };
    let edges = vec![
        association(ids[0], "prior").with_last_seen("2025-02-01T12:00:00Z"),
        association(ids[1], "current").with_last_seen("2025-02-01T12:01:00Z"),
    ];
    let view = TopologyView::new(
        ids.iter().map(|id| canonical_device(id, id)).collect(),
        edges,
    );
    let mut builder = Builder::new("synthetic-forest".into(), 16).unwrap();
    builder
        .add_inventory(
            ids.iter()
                .enumerate()
                .map(|(i, id)| InventoryRow {
                    id: (*id).into(),
                    label: (*id).into(),
                    importance: if i == 0 { 0 } else { 1 },
                })
                .collect(),
        )
        .unwrap();
    let candidate = builder
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    let adjacent = |a: &str, b: &str| {
        candidate.positions.iter().any(|p| {
            (p.device_id == a && p.parent_id.as_deref() == Some(b))
                || (p.device_id == b && p.parent_id.as_deref() == Some(a))
        })
    };
    assert!(!adjacent(ids[0], ids[2]));
    assert!(adjacent(ids[1], ids[2]));
    assert_eq!(candidate.world.relations.len(), 2);
}

#[test]
fn roaming_client_with_only_stale_evidence_is_not_attached() {
    let ap = "sr:ap.example.test";
    let client = "sr:tablet.example.test";
    let stale = view_edge(
        "ATTACHED_TO",
        "expired-association",
        (ap, 0, "wireless"),
        (client, 0, "radio-a"),
        "endpoint-attachment",
        false,
    )
    .with_stale(true)
    .with_last_seen("2025-02-01T12:00:00Z");
    let view = TopologyView::new(
        vec![canonical_device(ap, ap), canonical_device(client, client)],
        vec![stale],
    );
    let candidate = Builder::new("synthetic-expired-association".into(), 16)
        .unwrap()
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();

    assert_eq!(candidate.positions.len(), 2);
    assert!(candidate.positions.iter().all(|p| p.parent_id.is_none()));
    assert_eq!(candidate.world.relations.len(), 1);
    assert!(candidate.world.relations[0].stale);
}

#[test]
fn physical_forest_wins_over_an_inferred_shortcut() {
    let ids = [
        "sr:router.example.test",
        "sr:access.example.test",
        "sr:leaf.example.test",
    ];
    let edges = vec![
        view_edge(
            "CANONICAL_TOPOLOGY",
            "physical-ra",
            (ids[0], 1, "p1"),
            (ids[1], 1, "p1"),
            "direct-physical",
            true,
        ),
        view_edge(
            "CANONICAL_TOPOLOGY",
            "physical-al",
            (ids[1], 2, "p2"),
            (ids[2], 1, "p1"),
            "direct-physical",
            true,
        ),
        view_edge(
            "INFERRED_TO",
            "inferred-rl",
            (ids[0], 0, ""),
            (ids[2], 0, ""),
            "inferred",
            false,
        ),
        view_edge(
            "ATTACHED_TO",
            "inferred-ra",
            (ids[0], 0, ""),
            (ids[1], 0, ""),
            "inferred-segment",
            false,
        ),
    ];
    let view = TopologyView::new(
        ids.iter().map(|id| canonical_device(id, id)).collect(),
        edges,
    );
    let mut builder = Builder::new("synthetic-forest".into(), 16).unwrap();
    builder
        .add_inventory(
            ids.iter()
                .enumerate()
                .map(|(i, id)| InventoryRow {
                    id: (*id).into(),
                    label: (*id).into(),
                    importance: if i == 0 { 0 } else { 1 },
                })
                .collect(),
        )
        .unwrap();
    let candidate = builder
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    let leaf = candidate
        .positions
        .iter()
        .find(|row| row.device_id == ids[2])
        .unwrap();
    assert_eq!(leaf.parent_id.as_deref(), Some(ids[1]));
    assert_eq!(candidate.world.relations.len(), 4);
    // Reload keeps every cross-link while preserving the already authored tree.
    let mut cold = Builder::new("synthetic-forest".into(), 16).unwrap();
    cold.add_positions(candidate.positions).unwrap();
    cold.add_relations(candidate.relations.to_vec()).unwrap();
    let restored = cold.finish().unwrap();
    assert_eq!(restored.relations.len(), 4);
    let detail = restored
        .geometry
        .detail(&DetailScope::Neighborhood(ids[0].into()), None)
        .unwrap();
    assert_eq!(detail.relations.len(), 4);
    for z in [0, 8, 16] {
        let p = restored.geometry.search(ids[0]).unwrap();
        let tile = restored
            .geometry
            .tile(Cell::at_point(z, p.x, p.y).unwrap(), Budget::default())
            .unwrap();
        let page = restored
            .geometry
            .tile_relations(&tile.selection, None, 256)
            .unwrap();
        assert!(page.next.is_none());
        assert!(page
            .relations
            .iter()
            .all(|row| row.relation_id.starts_with("physical-")));
    }
    let edges: Vec<_> = ids
        .iter()
        .flat_map(|id| {
            let p = restored.geometry.search(id).unwrap();
            let tile = restored
                .geometry
                .tile(Cell::at_point(16, p.x, p.y).unwrap(), Budget::default())
                .unwrap();
            let page = restored
                .geometry
                .tile_relations(&tile.selection, None, 256)
                .unwrap();
            for row in page.relations {
                let edge = tile
                    .edges
                    .iter()
                    .find(|edge| edge.id == row.rendered_edge_id)
                    .unwrap();
                let expected = if row.relation_id.starts_with("inferred-") {
                    TopologyClass::Inferred
                } else {
                    TopologyClass::Backbone
                };
                assert_eq!(
                    edge.topology_class, expected,
                    "selector crossed graph classes"
                );
            }
            tile.edges.into_iter()
        })
        .collect();
    assert!(edges.iter().any(|edge| edge.id == "physical-ra"
        && edge.topology_class == TopologyClass::Backbone
        && edge.count == 1));
    assert!(edges
        .iter()
        .all(|edge| edge.topology_class == TopologyClass::Backbone));
}

#[test]
fn stale_backbone_shortcut_stays_out_of_the_overview_and_the_packet_path() {
    let router = "sr:router.example.test";
    let access = "sr:access.example.test";
    let leaf = "sr:leaf.example.test";
    let ids = [router, access, leaf];
    let edges = vec![
        view_edge(
            "CANONICAL_TOPOLOGY",
            "physical-ra",
            (router, 1, "p1"),
            (access, 1, "p1"),
            "direct-physical",
            true,
        ),
        view_edge(
            "CANONICAL_TOPOLOGY",
            "physical-al",
            (access, 2, "p2"),
            (leaf, 1, "p1"),
            "direct-physical",
            true,
        ),
        view_edge(
            "CANONICAL_TOPOLOGY",
            "stale-ac",
            (router, 3, "p3"),
            (leaf, 2, "p2"),
            "direct-physical",
            true,
        )
        .with_stale(true),
    ];
    let view = TopologyView::new(
        ids.iter().map(|id| canonical_device(id, id)).collect(),
        edges,
    );
    let mut builder = Builder::new("synthetic-stale-forest".into(), 16).unwrap();
    builder
        .add_inventory(
            ids.iter()
                .enumerate()
                .map(|(index, id)| InventoryRow {
                    id: (*id).into(),
                    label: (*id).into(),
                    importance: if index == 0 { 0 } else { 1 },
                })
                .collect(),
        )
        .unwrap();
    let candidate = builder
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    let placed = candidate
        .positions
        .iter()
        .find(|row| row.device_id == leaf)
        .unwrap();
    assert_eq!(placed.parent_id.as_deref(), Some(access));
    let stale = candidate
        .relations
        .iter()
        .find(|row| row.relation_id == "stale-ac")
        .unwrap();
    assert!(stale.stale);
    assert!(!stale.telemetry_eligible);
    assert!(candidate
        .relations
        .iter()
        .any(|row| row.relation_id == "physical-ra" && !row.stale && row.telemetry_eligible));
    let stats = &candidate.pipeline_stats;
    assert_eq!(stats.raw_links, 3);
    assert_eq!(stats.final_edges, 3);
    assert_eq!(stats.final_direct, 3);
    assert_eq!(stats.final_inferred, 0);
    assert_eq!(stats.edge_class_observed, None);
    let restored = {
        let mut cold = Builder::new("synthetic-stale-forest".into(), 16).unwrap();
        cold.add_positions(candidate.positions).unwrap();
        cold.add_relations(candidate.relations.to_vec()).unwrap();
        cold.finish().unwrap()
    };
    let detail = restored
        .geometry
        .detail(&DetailScope::Neighborhood(router.into()), None)
        .unwrap();
    assert!(detail.relations.iter().any(|row| row.id == "stale-ac"));
    for id in ids {
        for z in [0, 8, 16] {
            let point = restored.geometry.search(id).unwrap();
            let tile = restored
                .geometry
                .tile(
                    Cell::at_point(z, point.x, point.y).unwrap(),
                    Budget::default(),
                )
                .unwrap();
            let page = restored
                .geometry
                .tile_relations(&tile.selection, None, 256)
                .unwrap();
            assert!(page
                .relations
                .iter()
                .all(|row| row.relation_id != "stale-ac"));
            assert!(tile.edges.iter().all(|edge| !edge.stale));
        }
    }
}

#[test]
fn unknown_evidence_stays_out_of_backbone_publication_counts() {
    let left = "sr:unknown-left.example.test";
    let right = "sr:unknown-right.example.test";
    let view = TopologyView::new(
        vec![canonical_device(left, left), canonical_device(right, right)],
        vec![
            view_edge(
                "CANONICAL_TOPOLOGY",
                "missing-evidence",
                (left, 1, "p1"),
                (right, 1, "p1"),
                "",
                false,
            ),
            view_edge(
                "CANONICAL_TOPOLOGY",
                "unrecognized-evidence",
                (left, 2, "p2"),
                (right, 2, "p2"),
                "unrecognized",
                false,
            ),
        ],
    );
    let candidate = Builder::new("synthetic-unknown-evidence".into(), 16)
        .unwrap()
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();

    assert_eq!(candidate.pipeline_stats.final_edges, 2);
    assert_eq!(candidate.pipeline_stats.edge_class_backbone, 0);
    assert_eq!(candidate.pipeline_stats.backbone_edge_count, 0);
    assert_eq!(candidate.pipeline_stats.edge_class_unknown, 2);
}

#[test]
fn logical_relations_are_not_reported_as_physical_backbone() {
    let left = "sr:logical-left.example.test";
    let right = "sr:logical-right.example.test";
    let mut logical = RelationRow::canonical(edge(left, right, 1, 0));
    logical.relation_id = "logical-only".into();
    logical.evidence_class = Some("direct-logical".into());
    let candidate = Builder::new("synthetic-logical-counts".into(), 16)
        .unwrap()
        .reconcile(SourceGraph {
            devices: BTreeMap::from([(left.into(), device(left)), (right.into(), device(right))]),
            relations: BTreeMap::from([(logical.relation_id.clone(), logical)]),
            external_devices: BTreeMap::new(),
            external_relations: BTreeMap::new(),
            egress_truncated: false,
            invalid_egress: Default::default(),
            egress_claims: Default::default(),
            raw_links: 1,
            learned_ports: Default::default(),
        })
        .unwrap();

    assert_eq!(candidate.pipeline_stats.edge_class_backbone, 0);
    assert_eq!(candidate.pipeline_stats.backbone_edge_count, 0);
    assert_eq!(candidate.pipeline_stats.edge_class_logical, 1);
}

#[test]
fn aged_attachment_and_hosted_links_stay_connected() {
    let router = "sr:router.example.test";
    let access = "sr:access.example.test";
    let peer = "sr:peer.example.test";
    let leaf = "sr:leaf.example.test";
    let guest = "sr:guest.example.test";
    let ids = [router, access, peer, leaf, guest];
    let attach_stale = view_edge(
        "ATTACHED_TO",
        "attach-stale",
        (router, 2, "p2"),
        (access, 2, "p2"),
        "direct-physical",
        true,
    )
    .with_stale(true)
    .with_last_seen("2020-01-01T00:00:00Z");
    let stale_key = attach_stale.edge().link_key().to_owned();
    let edges = vec![
        view_edge(
            "ATTACHED_TO",
            "attach-fresh",
            (router, 1, "p1"),
            (access, 1, "p1"),
            "direct-physical",
            true,
        )
        .with_last_seen("2024-02-01T00:00:00Z"),
        attach_stale,
        view_edge(
            "ATTACHED_TO",
            "attach-al",
            (access, 3, "p3"),
            (leaf, 1, "p1"),
            "direct-physical",
            true,
        )
        .with_last_seen("2024-02-01T00:00:00Z"),
        view_edge(
            "ATTACHED_TO",
            "attach-peer-leaf",
            (peer, 1, "p1"),
            (leaf, 3, "p3"),
            "direct-physical",
            true,
        )
        .with_last_seen("2024-02-01T00:00:00Z"),
        view_edge(
            "ATTACHED_TO",
            "attach-shortcut",
            (router, 4, "p4"),
            (leaf, 2, "p2"),
            "direct-physical",
            true,
        )
        .with_stale(true)
        .with_last_seen("2019-01-01T00:00:00Z"),
        view_edge(
            "CANONICAL_TOPOLOGY",
            "backbone-shortcut",
            (router, 6, "p6"),
            (leaf, 4, "p4"),
            "direct-physical",
            true,
        )
        .with_stale(true)
        .with_last_seen("2018-01-01T00:00:00Z"),
        view_edge(
            "HOSTED_ON",
            "hosted-guest",
            (access, 5, "p5"),
            (guest, 1, "p1"),
            "hosted-virtual",
            true,
        )
        .with_last_seen("2024-03-01T00:00:00Z"),
    ];
    let devices: Vec<_> = ids.iter().map(|id| canonical_device(id, id)).collect();
    let mut builder = Builder::new("synthetic-aged-attachment".into(), 16).unwrap();
    builder
        .add_inventory(
            ids.iter()
                .enumerate()
                .map(|(index, id)| InventoryRow {
                    id: (*id).into(),
                    label: (*id).into(),
                    importance: if index == 0 { 0 } else { 1 },
                })
                .collect(),
        )
        .unwrap();
    let candidate = builder
        .reconcile(
            SourceGraph::from_view(TopologyView::new(devices.clone(), edges.clone())).unwrap(),
        )
        .unwrap();
    let row = |id: &str| {
        candidate
            .relations
            .iter()
            .find(|row| row.relation_id == id)
            .unwrap_or_else(|| panic!("missing {id}"))
    };
    let aged = row("attach-stale");
    assert!(aged.stale);
    assert!(!aged.telemetry_eligible);
    assert_eq!(aged.last_seen.as_deref(), Some("2020-01-01T00:00:00Z"));
    let fresh = row("attach-fresh");
    assert!(!fresh.stale);
    assert!(!fresh.telemetry_eligible);
    assert_eq!(fresh.last_seen.as_deref(), Some("2024-02-01T00:00:00Z"));
    let hosted = row("hosted-guest");
    assert!(!hosted.stale);
    assert!(!hosted.telemetry_eligible);
    assert_eq!(hosted.last_seen.as_deref(), Some("2024-03-01T00:00:00Z"));
    assert!(row("attach-shortcut").stale);
    assert_eq!(
        candidate
            .positions
            .iter()
            .find(|row| row.device_id == leaf)
            .unwrap()
            .parent_id
            .as_deref(),
        Some(access)
    );
    assert!(candidate
        .relations
        .iter()
        .any(|row| row.relation_id == "backbone-shortcut" && row.stale));
    assert!(candidate
        .relations
        .iter()
        .any(|row| row.relation_id == "attach-peer-leaf" && !row.stale));
    assert!(candidate.positions.iter().any(|row| row.device_id == guest));
    let geometry = &candidate.world.geometry;
    let detail = geometry
        .detail(&DetailScope::Neighborhood(router.into()), None)
        .unwrap();
    assert!(detail
        .relations
        .iter()
        .any(|row| row.id == "attach-shortcut"));
    assert!(detail
        .relations
        .iter()
        .any(|row| row.id == "backbone-shortcut"));
    let mut split = false;
    for z in [0_u8, 8, 16] {
        let point = geometry.search(router).unwrap();
        let tile = geometry
            .tile(
                Cell::at_point(z, point.x, point.y).unwrap(),
                Budget::default(),
            )
            .unwrap();
        let members = |id: &str| {
            tile.edges.iter().find(|edge| {
                let page = geometry
                    .bundle_detail(&tile.selection, &edge.id, None)
                    .unwrap();
                let ids: BTreeSet<_> = page.relations.iter().map(|row| row.id.as_str()).collect();
                assert!(
                    !(ids.contains("attach-fresh") && ids.contains("attach-stale")),
                    "bundle {} mixed current and stale attachments",
                    edge.id
                );
                assert!(!ids.contains("attach-shortcut"));
                assert!(!ids.contains("backbone-shortcut"));
                ids.contains(id)
            })
        };
        if let (Some(current), Some(known)) = (members("attach-fresh"), members("attach-stale")) {
            assert_ne!(current.id, known.id);
            assert_eq!(current.topology_class, known.topology_class);
            assert_eq!(current.topology_class, TopologyClass::Endpoints);
            assert!(!current.stale);
            assert!(known.stale);
            assert_eq!(
                (current.source, current.target),
                (known.source, known.target)
            );
            let only = |edge_id: &str, relation_id: &str| {
                let page = geometry
                    .bundle_detail(&tile.selection, edge_id, None)
                    .unwrap();
                assert_eq!(
                    page.relations
                        .iter()
                        .map(|row| row.id.as_str())
                        .collect::<Vec<_>>(),
                    vec![relation_id]
                );
            };
            only(&current.id, "attach-fresh");
            only(&known.id, "attach-stale");
            split = true;
        }
    }
    assert!(split);
    let restored = {
        let mut cold = Builder::new("synthetic-aged-attachment".into(), 16).unwrap();
        cold.add_positions(candidate.positions.clone()).unwrap();
        cold.add_relations(candidate.relations.to_vec()).unwrap();
        cold.finish().unwrap()
    };
    let stored = restored
        .relations
        .iter()
        .find(|row| row.relation_id == "attach-stale")
        .unwrap();
    assert!(stored.stale);
    assert_eq!(stored.last_seen.as_deref(), Some("2020-01-01T00:00:00Z"));
    let refreshed = edges
        .into_iter()
        .map(|edge| {
            if edge.edge().link_key() == stale_key {
                edge.with_stale(false)
                    .with_last_seen("2024-06-01T00:00:00Z")
            } else {
                edge
            }
        })
        .collect();
    let mut next = Builder::new("synthetic-aged-attachment".into(), 16).unwrap();
    next.add_inventory(
        ids.iter()
            .enumerate()
            .map(|(index, id)| InventoryRow {
                id: (*id).into(),
                label: (*id).into(),
                importance: if index == 0 { 0 } else { 1 },
            })
            .collect(),
    )
    .unwrap();
    next.add_positions(candidate.positions).unwrap();
    next.add_relations(candidate.relations.to_vec()).unwrap();
    let again = next
        .reconcile(SourceGraph::from_view(TopologyView::new(devices, refreshed)).unwrap())
        .unwrap();
    let current = again
        .relations
        .iter()
        .find(|row| row.relation_id == "attach-stale")
        .unwrap();
    assert!(!current.stale);
    assert_eq!(current.last_seen.as_deref(), Some("2024-06-01T00:00:00Z"));
}

fn stamp(mut row: RelationRow, last_seen: Option<&str>) -> RelationRow {
    row.last_seen = last_seen.map(str::to_owned);
    row
}

fn placed(id: &str, x: u32, y: u32) -> PositionRow {
    PositionRow {
        device_id: id.into(),
        label: "Synthetic device".into(),
        x,
        y,
        min_zoom: 0,
        parent_id: None,
        component_id: "synthetic-component".into(),
        component_z: 0,
        component_x: 0,
        component_y: 0,
        placement_depth: 4,
        active: true,
    }
}

#[test]
fn bundle_observation_time_is_shared_across_members() {
    let a = "sr:seen-a.example.test";
    let b = "sr:seen-b.example.test";
    let c = "sr:seen-c.example.test";
    let d = "sr:seen-d.example.test";
    let e = "sr:seen-e.example.test";
    let mut builder = Builder::new("synthetic-observation".into(), 16).unwrap();
    builder
        .add_positions(vec![
            placed(a, 100, 100),
            placed(b, 8_000_000, 100),
            placed(c, 100, 8_000_000),
            placed(d, 8_000_000, 8_000_000),
            placed(e, 4_000_000, 4_000_000),
        ])
        .unwrap();
    builder
        .add_relations(vec![
            stamp(
                physical("invented-shared-1", a, b, 1, "p1", 1, "p1"),
                Some("2020-01-01T00:00:00Z"),
            ),
            stamp(
                physical("invented-shared-2", a, b, 2, "p2", 2, "p2"),
                Some("2020-01-01T00:00:00Z"),
            ),
            stamp(
                physical("invented-mixed-1", b, c, 1, "p1", 1, "p1"),
                Some("2020-01-01T00:00:00Z"),
            ),
            stamp(
                physical("invented-mixed-2", b, c, 2, "p2", 2, "p2"),
                Some("2024-02-01T00:00:00Z"),
            ),
            stamp(
                physical("invented-single", c, d, 1, "p1", 1, "p1"),
                Some("2024-06-01T00:00:00Z"),
            ),
            stamp(
                physical("invented-blank-1", d, e, 1, "p1", 1, "p1"),
                Some(""),
            ),
            stamp(physical("invented-blank-2", d, e, 2, "p2", 2, "p2"), None),
        ])
        .unwrap();
    let world = builder.finish().unwrap();
    let tile = world
        .geometry
        .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
        .unwrap();
    let mut observed = BTreeMap::new();
    for edge in &tile.edges {
        let info = world
            .geometry
            .bundle_info(&tile.selection, &edge.id)
            .unwrap();
        let page = world
            .geometry
            .bundle_detail(&tile.selection, &edge.id, None)
            .unwrap();
        let ids: BTreeSet<_> = page.relations.iter().map(|row| row.id.clone()).collect();
        assert_eq!(ids.len() as u64, page.total_relations);
        observed.insert(ids, info.last_seen);
    }
    let members = |ids: &[&str]| {
        ids.iter()
            .map(|id| (*id).to_owned())
            .collect::<BTreeSet<_>>()
    };
    assert_eq!(
        observed[&members(&["invented-shared-1", "invented-shared-2"])].as_deref(),
        Some("2020-01-01T00:00:00Z")
    );
    assert_eq!(
        observed[&members(&["invented-mixed-1", "invented-mixed-2"])],
        None
    );
    assert_eq!(
        observed[&members(&["invented-single"])].as_deref(),
        Some("2024-06-01T00:00:00Z")
    );
    assert_eq!(
        observed[&members(&["invented-blank-1", "invented-blank-2"])],
        None
    );
}

#[test]
fn black_holed_graph_read_times_out_within_its_deadline() {
    // Completes the TCP handshake from its backlog, never answers.
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!(
        "dgraph://127.0.0.1:{}",
        listener.local_addr().unwrap().port()
    );
    let started = std::time::Instant::now();
    let (result, kind) = crate::runtime()
        .unwrap()
        .block_on(crate::async_read::read_topology_view(
            &url,
            "2026-01-01T00:00:00Z",
            std::time::Duration::from_millis(300),
        ));
    assert_eq!(kind, crate::async_read::Kind::Timeout);
    assert!(matches!(result, Err(reason) if reason.contains("timed out")));
    assert!(started.elapsed() < std::time::Duration::from_secs(5));
    drop(listener);
}

#[test]
fn an_async_read_permit_is_released_when_dropped() {
    static GATE: crate::admission::Gate = crate::admission::Gate::new(1);
    let permit = GATE.try_acquire().expect("first permit");
    assert!(GATE.try_acquire().is_none(), "the gate must be full");
    drop(permit);
    assert!(GATE.try_acquire().is_some());
}

const EXT_CORE: &str = "sr:core-01.example.test";
const EXT_EDGE: &str = "sr:edge-01.example.test";

/// Two internal devices, and one router egressing to a transit AS that hands off to a SaaS target.
fn egress_view() -> (TopologyView, dgraph_topology::EgressTopologyResult) {
    use dgraph_topology::{EgressTopologyResult, ExternalEdgeRef, ExternalNodeRef};

    let (core, edge_rtr) = (EXT_CORE, EXT_EDGE);
    let view = TopologyView::new(
        vec![
            canonical_device(core, "core-01"),
            canonical_device(edge_rtr, "edge-01"),
        ],
        vec![NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            edge(core, edge_rtr, 1, 100),
        )],
    );
    let egress = EgressTopologyResult {
        max_hops: 3,
        truncated: false,
        claims: Default::default(),
        egress_devices: vec![],
        external_nodes: vec![
            ExternalNodeRef {
                id: "asn:64512".into(),
                kind: "ASN".into(),
                label: Some("Example Transit".into()),
                asn: Some(64512),
                region: None,
                ip: None,
                rpki_state: Some("valid".into()),
                rtbh_active: Some(false),
                outage_state: None,
                port_speed_mbps: None,
                metro: None,
                iata: None,
                country_code: None,
            },
            ExternalNodeRef {
                id: "saas:example-api".into(),
                kind: "SaasTarget".into(),
                label: Some("Example API".into()),
                asn: None,
                region: None,
                ip: None,
                rpki_state: None,
                rtbh_active: None,
                outage_state: Some("healthy".into()),
                port_speed_mbps: None,
                metro: None,
                iata: None,
                country_code: None,
            },
        ],
        edges: vec![
            ExternalEdgeRef {
                src_id: edge_rtr.into(),
                dst_id: "asn:64512".into(),
                kind: "EGRESSES_TO".into(),
                border_asn: Some(64512),
                as_boundary_confidence: None,
                avg_rtt_us: Some(4200),
                loss_pct: Some(0.0),
                port_speed_mbps: Some(10_000),
                if_name: Some("eth0".into()),
                if_index: Some(2),
                egress_source: Some("manual".into()),
                egress_primary: Some(true),
                last_seen: Some("2026-11-27T00:00:00Z".into()),
            },
            ExternalEdgeRef {
                src_id: edge_rtr.into(),
                dst_id: "asn:64512".into(),
                kind: "EGRESSES_TO".into(),
                border_asn: Some(64512),
                as_boundary_confidence: None,
                avg_rtt_us: None,
                loss_pct: None,
                port_speed_mbps: Some(10_000),
                if_name: Some("eth1".into()),
                if_index: Some(3),
                egress_source: Some("bmp".into()),
                egress_primary: Some(true),
                last_seen: Some("2026-11-27T00:00:00Z".into()),
            },
            ExternalEdgeRef {
                src_id: "asn:64512".into(),
                dst_id: "saas:example-api".into(),
                kind: "BORDER_HANDOFF".into(),
                border_asn: Some(64512),
                as_boundary_confidence: None,
                avg_rtt_us: Some(8100),
                loss_pct: Some(0.0),
                port_speed_mbps: None,
                if_name: None,
                if_index: None,
                egress_source: Some("prefix_origin".into()),
                egress_primary: None,
                last_seen: Some("2026-11-27T00:00:00Z".into()),
            },
        ],
    };
    (view, egress)
}

#[test]
fn external_egress_reconciles_into_optional_layered_world_without_mutating_internal_tiles() {
    use serviceradar_topology_atlas::{HealthIndex, HealthObservation, HealthState};

    let edge_rtr = EXT_EDGE;
    let (view, egress) = egress_view();
    let source = SourceGraph::from_view_with_egress(view, Some(egress)).unwrap();
    let candidate = Builder::new("synthetic-ext-layout".into(), 16)
        .unwrap()
        .reconcile(source)
        .unwrap();

    // WorldInfo counts remain 100% internal.
    assert_eq!(candidate.world.info.node_count, 2);
    assert_eq!(candidate.world.info.relation_count, 1);
    assert!(candidate.world.external_geometry.is_some());

    // Internal-only tile excludes external nodes/edges.
    let internal_tile = candidate
        .world
        .world_for_layers(false)
        .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
        .unwrap();
    assert!(internal_tile
        .edges
        .iter()
        .all(|e| e.topology_class != TopologyClass::External));
    assert_eq!(internal_tile.device_count, 2);

    // Layered tile includes TopologyClass::External edges for router -> interface -> upstream ASN,
    // and excludes nodes beyond the upstream ASN (such as SaasTarget).
    let layered_tile = candidate
        .world
        .world_for_layers(true)
        .tile(Cell::new(0, 0, 0).unwrap(), Budget::default())
        .unwrap();
    assert!(layered_tile
        .edges
        .iter()
        .any(|e| e.topology_class == TopologyClass::External));
    assert_eq!(layered_tile.device_count, 3);

    // Health projection works cleanly against the layered selection.
    let mut health = HealthIndex::new(&candidate.world.geometry, 1).unwrap();
    health
        .apply(
            &candidate.world.geometry,
            1,
            &[HealthObservation {
                device_id: edge_rtr.into(),
                state: HealthState::Healthy,
            }],
        )
        .unwrap();
    let target = candidate
        .world
        .world_for_revision(layered_tile.selection.world_revision());
    let projected = health
        .tile_health_projected(&candidate.world.geometry, target, &layered_tile.selection)
        .unwrap();
    assert_eq!(projected.glyphs.len(), layered_tile.glyphs.len());
    let total_healthy: u64 = projected.glyphs.iter().map(|g| g.counts.healthy).sum();
    assert_eq!(total_healthy, 1);

    // Cold-reload from persisted positions + relations reconstructs both worlds identically.
    let cold_world = imported(&candidate).finish().unwrap();
    assert_eq!(cold_world.info.node_count, 2);
    assert_eq!(cold_world.info.relation_count, 1);
    assert!(cold_world.external_geometry.is_some());
    assert!(cold_world.search("asn:64512").is_some());
    assert!(cold_world.search("saas:example-api").is_none());
}

#[test]
fn persisted_counts_include_the_external_layer_a_publication_writes() {
    let counts = |candidate: &crate::model::Candidate| {
        (
            candidate.persisted_node_count,
            candidate.persisted_relation_count,
        )
    };
    // The published world before egress was discovered holds internal rows only.
    let (view, _) = egress_view();
    let first = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(SourceGraph::from_view_with_egress(view, None).unwrap())
        .unwrap();
    assert_eq!(counts(&first), (2, 1));

    let (view, egress) = egress_view();
    let next = imported(&first)
        .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
        .unwrap();
    // The world view keeps its internal-only counts.
    assert_eq!(
        (next.world.info.node_count, next.world.info.relation_count),
        (2, 1)
    );

    // A relayout stages every candidate row; publication then counts the active ones.
    // 2 internal + 1 upstream ASN = 3 nodes; 1 internal + 2 per-interface egress edges = 3 relations.
    let staged = (
        next.positions.iter().filter(|row| row.active).count() as u64,
        next.relations.iter().filter(|row| row.active).count() as u64,
    );
    assert_eq!(staged, (3, 3));
    assert_eq!(counts(&next), (3, 3));

    // An incremental publication applies the deltas to the rows already persisted.
    let mut nodes: BTreeSet<String> = first
        .positions
        .iter()
        .filter(|row| row.active)
        .map(|row| row.device_id.clone())
        .collect();
    let mut relations: BTreeSet<String> = first
        .relations
        .iter()
        .filter(|row| row.active)
        .map(|row| row.relation_id.clone())
        .collect();
    let deltas = &next.deltas;
    nodes.extend(
        deltas
            .insert_positions
            .iter()
            .map(|&i| next.positions[i].device_id.clone()),
    );
    nodes.extend(deltas.activate_device_ids.iter().cloned());
    relations.extend(
        deltas
            .upsert_relations
            .iter()
            .map(|&i| next.relations[i].relation_id.clone()),
    );
    for id in &deltas.deactivate_device_ids {
        nodes.remove(id);
    }
    for id in &deltas.deactivate_relation_ids {
        relations.remove(id);
    }
    assert_eq!(counts(&next), (nodes.len() as u64, relations.len() as u64));

    // Egress disappears: the external positions stay as inactive reservations but are not counted.
    let (view, _) = egress_view();
    let removed = imported(&next)
        .reconcile(SourceGraph::from_view_with_egress(view, None).unwrap())
        .unwrap();
    assert!(removed
        .positions
        .iter()
        .any(|row| !row.active && row.device_id.starts_with("asn:")));
    assert_eq!(counts(&removed), (2, 1));
}

#[test]
fn obstructed_external_position_publishes_a_relocation_without_a_graph_change() {
    let source = || {
        let (view, egress) = egress_view();
        SourceGraph::from_view_with_egress(view, Some(egress)).unwrap()
    };
    let find = |candidate: &crate::model::Candidate, id: &str| {
        candidate
            .positions
            .iter()
            .find(|row| row.device_id == id)
            .unwrap()
            .clone()
    };
    let mut obstructed = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(source())
        .unwrap();

    // Put the upstream ASN on the ray from its router through the other device.
    let router = find(&obstructed, EXT_EDGE).position();
    let blocker = find(&obstructed, EXT_CORE).position();
    let step = |from: u32, to: u32, n: i64| {
        u32::try_from(i64::from(from) + (i64::from(to) - i64::from(from)) * n / 8).unwrap()
    };
    let (x, y) = (9..)
        .map(|n| (step(router.x, blocker.x, n), step(router.y, blocker.y, n)))
        .find(|&(x, y)| !router.component.contains(x, y))
        .unwrap();
    let cell = Cell::at_point(router.component.z + 2, x, y).unwrap();
    let row = obstructed
        .positions
        .iter_mut()
        .find(|row| row.device_id == "asn:64512")
        .unwrap();
    (row.x, row.y) = (x, y);
    (row.component_z, row.component_x, row.component_y) = (cell.z, cell.x, cell.y);

    let moved = imported(&obstructed).reconcile(source()).unwrap();
    assert_eq!(moved.source_digest, obstructed.source_digest);
    assert_eq!(moved.world.info.layout_version, "synthetic-layout");
    let relocated: Vec<_> = moved
        .deltas
        .relocate_positions
        .iter()
        .map(|&i| moved.positions[i].device_id.as_str())
        .collect();
    assert_eq!(relocated, ["asn:64512"]);
    let after = find(&moved, "asn:64512");
    assert_ne!((after.x, after.y), (x, y));
    for id in [EXT_CORE, EXT_EDGE] {
        assert_eq!(
            find(&moved, id).position(),
            find(&obstructed, id).position()
        );
    }

    let stable = imported(&moved).reconcile(source()).unwrap();
    assert!(stable.deltas.relocate_positions.is_empty());
    assert_eq!(find(&stable, "asn:64512").position(), after.position());
}

#[test]
fn active_non_stale_internal_edges_steer_egress_relocation_while_stale_edges_do_not() {
    use dgraph_topology::{EgressTopologyResult, ExternalEdgeRef, ExternalNodeRef};

    let router = EXT_EDGE;
    let wall_a = "sr:wall-a.example.test";
    let wall_b = "sr:wall-b.example.test";
    let component = Cell::new(1, 0, 0).unwrap();
    let unit = component.width() / 8;
    let obstructed_cell = Cell::new(3, 1, 4).unwrap();
    let (ox, oy) = obstructed_cell.origin();

    let persisted_positions = vec![
        PositionRow {
            device_id: router.into(),
            label: "edge-01".into(),
            x: 4 * unit,
            y: 6 * unit,
            min_zoom: 8,
            parent_id: None,
            component_id: router.into(),
            component_z: component.z,
            component_x: component.x,
            component_y: component.y,
            placement_depth: 4,
            active: true,
        },
        PositionRow {
            device_id: wall_a.into(),
            label: "wall-a".into(),
            x: unit,
            y: 7 * unit,
            min_zoom: 8,
            parent_id: Some(router.into()),
            component_id: router.into(),
            component_z: component.z,
            component_x: component.x,
            component_y: component.y,
            placement_depth: 4,
            active: true,
        },
        PositionRow {
            device_id: wall_b.into(),
            label: "wall-b".into(),
            x: 7 * unit,
            y: 7 * unit,
            min_zoom: 8,
            parent_id: Some(router.into()),
            component_id: router.into(),
            component_z: component.z,
            component_x: component.x,
            component_y: component.y,
            placement_depth: 4,
            active: true,
        },
        PositionRow {
            device_id: "asn:64512".into(),
            label: "Example Transit".into(),
            x: ox + obstructed_cell.width() / 2,
            y: oy + obstructed_cell.width() / 2,
            min_zoom: 4,
            parent_id: None,
            component_id: "ext:asn:64512".into(),
            component_z: obstructed_cell.z,
            component_x: obstructed_cell.x,
            component_y: obstructed_cell.y,
            placement_depth: 2,
            active: true,
        },
    ];

    let source = |wall_stale: bool| {
        let mut wall_edge = view_edge(
            "CANONICAL_TOPOLOGY",
            "wall-ab",
            (wall_a, 2, "eth1"),
            (wall_b, 2, "eth1"),
            "direct-physical",
            true,
        );
        if wall_stale {
            wall_edge = wall_edge.with_stale(true);
        }
        let view = TopologyView::new(
            vec![
                canonical_device(router, "edge-01"),
                canonical_device(wall_a, "wall-a"),
                canonical_device(wall_b, "wall-b"),
            ],
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "uplink-a",
                    (router, 1, "eth0"),
                    (wall_a, 1, "eth0"),
                    "direct-physical",
                    true,
                ),
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "uplink-b",
                    (router, 2, "eth1"),
                    (wall_b, 1, "eth0"),
                    "direct-physical",
                    true,
                ),
                wall_edge,
            ],
        );
        let egress = EgressTopologyResult {
            max_hops: 3,
            truncated: false,
            claims: Default::default(),
            egress_devices: vec![],
            external_nodes: vec![ExternalNodeRef {
                id: "asn:64512".into(),
                kind: "ASN".into(),
                label: Some("Example Transit".into()),
                asn: Some(64512),
                region: None,
                ip: None,
                rpki_state: Some("valid".into()),
                rtbh_active: Some(false),
                outage_state: None,
                port_speed_mbps: None,
                metro: None,
                iata: None,
                country_code: None,
            }],
            edges: vec![ExternalEdgeRef {
                src_id: router.into(),
                dst_id: "asn:64512".into(),
                kind: "EGRESSES_TO".into(),
                border_asn: Some(64512),
                as_boundary_confidence: None,
                avg_rtt_us: Some(4200),
                loss_pct: Some(0.0),
                port_speed_mbps: Some(10_000),
                if_name: Some("eth2".into()),
                if_index: Some(3),
                egress_source: Some("manual".into()),
                egress_primary: Some(true),
                last_seen: Some("2026-11-27T00:00:00Z".into()),
            }],
        };
        SourceGraph::from_view_with_egress(view, Some(egress)).unwrap()
    };

    let build_from_persisted = || {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder.add_positions(persisted_positions.clone()).unwrap();
        builder
    };
    let find = |candidate: &crate::model::Candidate, id: &str| {
        candidate
            .positions
            .iter()
            .find(|row| row.device_id == id)
            .unwrap()
            .clone()
    };

    // Stale physical wall edge is excluded from base_edges, so the persisted ASN stays put.
    let stale_result = build_from_persisted().reconcile(source(true)).unwrap();
    assert_eq!(stale_result.world.info.layout_version, "synthetic-layout");
    assert!(stale_result.deltas.relocate_positions.is_empty());
    let stale_asn = find(&stale_result, "asn:64512");
    assert_eq!(
        (
            stale_asn.component_z,
            stale_asn.component_x,
            stale_asn.component_y
        ),
        (obstructed_cell.z, obstructed_cell.x, obstructed_cell.y)
    );

    // Active non-stale physical wall edge is wired into reconcile_layer and forces relocation.
    let active_result = build_from_persisted().reconcile(source(false)).unwrap();
    assert_eq!(active_result.world.info.layout_version, "synthetic-layout");
    let relocated: Vec<_> = active_result
        .deltas
        .relocate_positions
        .iter()
        .map(|&i| active_result.positions[i].device_id.as_str())
        .collect();
    assert_eq!(relocated, ["asn:64512"]);
    let moved_asn = find(&active_result, "asn:64512");
    assert_ne!(
        (
            moved_asn.component_z,
            moved_asn.component_x,
            moved_asn.component_y
        ),
        (obstructed_cell.z, obstructed_cell.x, obstructed_cell.y)
    );
    for row in persisted_positions.iter().take(3) {
        assert_eq!(
            find(&active_result, &row.device_id).position(),
            row.position()
        );
    }

    // Reconciling the relocated world again is strictly idempotent.
    let stable = imported(&active_result).reconcile(source(false)).unwrap();
    assert!(stable.deltas.relocate_positions.is_empty());
    assert_eq!(find(&stable, "asn:64512").position(), moved_asn.position());
}

#[test]
fn dual_radio_endpoint_is_a_leaf_but_mesh_transit_survives() {
    let ids = ["root", "relay", "other", "client"];
    let edges = vec![
        view_edge(
            "CONNECTS_TO",
            "mesh",
            ("root", 1, "wireless"),
            ("relay", 1, "uplink"),
            "direct-physical",
            false,
        ),
        view_edge(
            "ATTACHED_TO",
            "first",
            ("other", 0, "wireless"),
            ("client", 1, "radio-one"),
            "endpoint-attachment",
            false,
        )
        .with_last_seen("2025-03-01T01:00:00Z"),
        view_edge(
            "ATTACHED_TO",
            "second",
            ("relay", 0, "wireless"),
            ("client", 2, "radio-two"),
            "endpoint-attachment",
            false,
        )
        .with_last_seen("2025-03-01T01:01:00Z"),
    ];
    let view = TopologyView::new(
        ids.iter().map(|id| canonical_device(id, id)).collect(),
        edges,
    );
    let mut builder = Builder::new("synthetic-radios".into(), 16).unwrap();
    builder
        .add_inventory(
            ids.iter()
                .enumerate()
                .map(|(i, id)| InventoryRow {
                    id: (*id).into(),
                    label: (*id).into(),
                    importance: if i == 0 { 0 } else { 1 },
                })
                .collect(),
        )
        .unwrap();
    let candidate = builder
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    let adjacent = |a: &str, b: &str| {
        candidate.positions.iter().any(|p| {
            (p.device_id == a && p.parent_id.as_deref() == Some(b))
                || (p.device_id == b && p.parent_id.as_deref() == Some(a))
        })
    };
    assert!(adjacent("root", "relay"));
    assert!(adjacent("relay", "client"));
    assert!(!adjacent("other", "client"));
    assert_eq!(candidate.world.relations.len(), 3);
}

#[test]
fn learned_guest_does_not_become_the_path_to_its_host() {
    let [guest, host, switch] = ["sr:a-guest", "sr:b-host", "sr:c-switch"];
    for (client_kind, uplink_kind, evidence) in [
        ("ATTACHED_TO", "ATTACHED_TO", "direct-physical"),
        ("INFERRED_TO", "INFERRED_TO", "inferred"),
        ("ATTACHED_TO", "INFERRED_TO", "inferred-segment"),
        ("INFERRED_TO", "ATTACHED_TO", "inferred-segment"),
    ] {
        let attachment = |kind, id, target| {
            view_edge(kind, id, (switch, 0, ""), (target, 0, ""), evidence, false)
        };
        let view = TopologyView::new(
            [guest, host, switch]
                .iter()
                .map(|id| canonical_device(id, id))
                .collect(),
            vec![
                attachment(client_kind, "client", guest),
                attachment(uplink_kind, "uplink", host),
                view_edge(
                    "HOSTED_ON",
                    "placement",
                    (guest, 0, ""),
                    (host, 0, ""),
                    "hosted-virtual",
                    false,
                ),
            ],
        );
        let candidate = Builder::new("synthetic-hosted".into(), 16)
            .unwrap()
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        assert_eq!(candidate.relations.len(), 3);
        let adjacent = |a: &str, b: &str| {
            candidate.positions.iter().any(|p| {
                (p.device_id == a && p.parent_id.as_deref() == Some(b))
                    || (p.device_id == b && p.parent_id.as_deref() == Some(a))
            })
        };
        assert!(adjacent(switch, host));
        assert!(adjacent(host, guest));
        assert!(!adjacent(switch, guest));
    }
}

#[test]
fn dedicated_interfaces_survive_reload_and_disappear_on_ambiguous_or_missing_inventory() {
    let (switch, host, guest) = (
        "sw.example.test",
        "compute.example.test",
        "guest.example.test",
    );
    let graph = || {
        let view = TopologyView::new(
            vec![
                canonical_device(switch, "switch"),
                canonical_device(host, "host"),
                canonical_device(guest, "guest"),
            ],
            vec![
                view_edge(
                    "ATTACHED_TO",
                    "access",
                    (switch, 8, "up"),
                    (host, 0, "02:12:34:56:78:9a"),
                    "direct-physical",
                    false,
                ),
                view_edge(
                    "HOSTED_ON",
                    "hosted",
                    (guest, 0, ""),
                    (host, 0, ""),
                    "hosted-virtual",
                    false,
                ),
            ],
        );
        SourceGraph::from_view(view).unwrap()
    };
    let nic = |index| {
        Binding::Physical(
            host.into(),
            index,
            "lan1".into(),
            Some("02123456789A".into()),
        )
    };
    let port = |index| Binding::Guest(host.into(), index, "tap742i3".into(), guest.into());
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    assert!(builder
        .add_bindings((0..501).map(|_| nic(44)).collect())
        .is_err());
    assert!(builder.add_bindings(vec![nic(44), port(0)]).is_err());
    builder.add_bindings(vec![nic(33), port(71)]).unwrap();
    let bound = builder.reconcile(graph()).unwrap();
    for (row, expected) in bound.relations.iter().zip([33, 71]) {
        assert_eq!(row.target_if_index, Some(expected));
        assert_eq!(row.dedicated_endpoint(), Some(Side::Target));
    }
    assert_eq!(
        bound.relations[1].target_if_name.as_deref(),
        Some("tap742i3")
    );
    assert_eq!(bound.world.interface_degrees, [[0, 1], [0, 1]]);
    let cold = imported(&bound).finish().unwrap();
    assert_eq!(cold.relations, bound.relations);
    assert_eq!(cold.interface_degrees, bound.world.interface_degrees);
    let mut ambiguous = imported(&bound);
    ambiguous.add_bindings(vec![nic(33), port(71)]).unwrap();
    ambiguous.add_bindings(vec![nic(44), port(72)]).unwrap();
    let missing = imported(&bound).reconcile(graph()).unwrap();
    let conflict = ambiguous.reconcile(graph()).unwrap();
    assert_eq!(missing.relations, conflict.relations);
    assert!(missing
        .relations
        .iter()
        .all(|r| !r.telemetry_eligible && r.target_if_index.is_none()));
    assert_eq!(missing.deltas.upsert_relations.len(), 2);
    assert_ne!(missing.source_digest, bound.source_digest);
}

#[test]
fn global_degree_counts_only_the_dedicated_side_and_rejects_shared_ports() {
    let host = "compute.example.test";
    let ids = [
        "left.example.test",
        "right.example.test",
        host,
        "bridge.example.test",
    ];
    let view = TopologyView::new(
        ids.iter().map(|id| canonical_device(id, id)).collect(),
        vec![
            view_edge(
                "ATTACHED_TO",
                "access",
                (ids[0], 9, "trunk"),
                (host, 0, "02-12-34-56-78-9A"),
                "direct-physical",
                false,
            ),
            view_edge(
                "ATTACHED_TO",
                "competing",
                (ids[1], 3, "downlink"),
                (host, 0, "02123456789a"),
                "direct-physical",
                false,
            ),
            view_edge(
                "ATTACHED_TO",
                "inferred",
                (ids[3], 3, "downlink"),
                (host, 0, "02123456789a"),
                "inferred-segment",
                true,
            ),
            view_edge(
                "CANONICAL_TOPOLOGY",
                "uplink",
                (ids[0], 9, "trunk"),
                (ids[3], 4, "link"),
                "direct-physical",
                true,
            ),
        ],
    );
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    builder
        .add_bindings(vec![Binding::Physical(
            host.into(),
            17,
            "lan0".into(),
            Some("02123456789A".into()),
        )])
        .unwrap();
    let result = builder
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    assert_eq!(result.world.interface_degrees[0][1], 2);
    assert_eq!(result.world.interface_degrees[1][1], 2);
    assert!(!result.relations[2].telemetry_eligible);
    assert_eq!(result.world.interface_degrees[3], [1, 1]);
}

#[test]
fn egress_requires_an_exact_router_binding_and_never_counts_an_asn_port() {
    let (view, egress) = egress_view();
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    builder
        .add_bindings(vec![
            Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), None),
            Binding::Physical(EXT_EDGE.into(), 19, "eth1".into(), None),
        ])
        .unwrap();
    let result = builder
        .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
        .unwrap();
    let external: Vec<_> = result
        .relations
        .iter()
        .filter(|r| r.kind == "EGRESSES_TO")
        .collect();
    assert_eq!(external.len(), 2);
    assert_eq!(external[0].dedicated_endpoint(), Some(Side::Source));
    assert_eq!(external[1].dedicated_endpoint(), None);
    let cold = imported(&result).finish().unwrap();
    assert_eq!(cold.interface_degrees, result.world.interface_degrees);
}

#[test]
fn resolves_physical_mac_before_merging_two_reports_of_the_same_cable() {
    let ids = ["router.example.test", "switch.example.test"];
    let graph = || {
        SourceGraph::from_view(TopologyView::new(
            ids.iter().map(|id| canonical_device(id, id)).collect(),
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "mac",
                    (ids[0], 0, "0212.3456.789a"),
                    (ids[1], 9, "p9"),
                    "direct-physical",
                    false,
                ),
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "name",
                    (ids[1], 9, "p9"),
                    (ids[0], 17, "lan0"),
                    "direct-physical",
                    false,
                ),
            ],
        ))
        .unwrap()
    };
    let nic = |id: &str, index, address: &str| {
        Binding::Physical(id.into(), index, "lan0".into(), Some(address.into()))
    };
    let build = |inventory| {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder.add_bindings(inventory).unwrap();
        builder.reconcile(graph()).unwrap()
    };

    let matched = build(vec![nic(ids[0], 17, "02:12:34:56:78:9a")]);
    assert_eq!(matched.relations.len(), 1);
    let resolved = &matched.relations[0];
    assert!(resolved.telemetry_eligible);
    assert_eq!(resolved.source_id, ids[0]);
    assert_eq!(resolved.source_if_index, Some(17));
    assert_eq!(matched.world.interface_degrees, vec![[1, 1]]);
    assert_eq!(
        imported(&matched).finish().unwrap().interface_degrees,
        vec![[1, 1]]
    );

    for inventory in [
        vec![nic(ids[1], 17, "02123456789a")],
        vec![nic(ids[0], 17, "02:1234-56:78:9a")],
        vec![
            nic(ids[0], 17, "02123456789a"),
            nic(ids[0], 18, "02123456789a"),
        ],
    ] {
        let unmatched = build(inventory);
        assert_eq!(unmatched.relations.len(), 2);
        assert!(unmatched.relations.iter().all(|r| !r.telemetry_eligible));
    }
}

#[test]
fn multiple_egress_peers_cannot_claim_the_same_router_port() {
    let (view, mut egress) = egress_view();
    egress.edges[1].if_index = Some(2);
    egress.edges[1].if_name = Some("eth0".into());
    egress.external_nodes[1].kind = "ASN".into();
    egress.external_nodes[1].id = "asn:64513".into();
    egress.external_nodes[1].asn = Some(64513);
    egress.edges[1].dst_id = "asn:64513".into();
    egress.edges[1].border_asn = Some(64513);
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    builder
        .add_bindings(vec![Binding::Physical(
            EXT_EDGE.into(),
            2,
            "eth0".into(),
            None,
        )])
        .unwrap();
    let result = builder
        .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
        .unwrap();
    let degrees: Vec<_> = result
        .relations
        .iter()
        .zip(&result.world.interface_degrees)
        .filter(|(r, _)| r.kind == "EGRESSES_TO")
        .map(|(_, d)| *d)
        .collect();
    assert_eq!(degrees, vec![[2, 0], [2, 0]]);
}

fn graph_pair(a: &str, b: &str, edges: Vec<NeighbourhoodEdge>) -> SourceGraph {
    SourceGraph::from_view(TopologyView::new(
        vec![canonical_device(a, a), canonical_device(b, b)],
        edges,
    ))
    .unwrap()
}

#[test]
fn active_wireguard_pair_requires_two_unique_current_tunnel_interfaces() {
    let a = "north.example.test";
    let b = "south.example.test";
    let graph = |protocol: &str| {
        let tunnel = NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            CanonicalEdge::new(
                a.into(),
                b.into(),
                0,
                0,
                0,
                0,
                0,
                true,
                protocol.into(),
                "direct-logical".into(),
                "high".into(),
                12,
                "wg-red".into(),
                21,
                "wg-blue".into(),
                "vpn".into(),
                "synthetic".into(),
            ),
        );
        graph_pair(a, b, vec![tunnel])
    };
    let build = |protocol: &str, inventory: Vec<Binding>| {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder.add_bindings(inventory).unwrap();
        builder.reconcile(graph(protocol)).unwrap()
    };
    let source = || Binding::Tunnel(a.into(), 12, "wg-red".into());
    let target = || Binding::Tunnel(b.into(), 21, "wg-blue".into());
    let connected = build("wireguard-derived", vec![source(), target()]);
    let row = &connected.relations[0];
    assert_eq!(row.dedicated_endpoint(), Some(Side::Both));
    assert_eq!(row.evidence_class.as_deref(), Some("direct-logical"));
    assert_eq!(connected.world.interface_degrees, vec![[1, 1]]);
    let cold = imported(&connected).finish().unwrap();
    assert_eq!(cold.relations[0].dedicated_endpoint(), Some(Side::Both));
    assert_eq!(cold.interface_degrees, vec![[1, 1]]);
    // Even an unmeasured second peer shares the local interface counter.
    let mut shared = graph("wireguard-derived");
    let other = "west.example.test";
    let mut second = shared.relations["vpn"].clone();
    second.relation_id = "vpn-alt".into();
    second.target_id = other.into();
    shared.devices.insert(other.into(), device(other));
    shared.relations.insert(second.relation_id.clone(), second);
    shared.raw_links += 1;
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    builder.add_bindings(vec![source(), target()]).unwrap();
    let shared = builder.reconcile(shared).unwrap();
    assert_eq!(shared.relations[0].dedicated_endpoint(), Some(Side::Both));
    assert_eq!(shared.relations[1].dedicated_endpoint(), None);
    assert_eq!(shared.world.interface_degrees[0], [2, 1]);
    assert_eq!(
        imported(&shared).finish().unwrap().interface_degrees[0],
        [2, 1]
    );

    for missing in [
        build("ospf", vec![source(), target()]),
        build("wireguard-derived", vec![source()]),
        build(
            "wireguard-derived",
            vec![source(), Binding::Tunnel(b.into(), 99, "wg-blue".into())],
        ),
        build(
            "wireguard-derived",
            vec![
                source(),
                target(),
                Binding::Tunnel(a.into(), 13, "wg-red".into()),
            ],
        ),
    ] {
        assert_eq!(missing.relations[0].dedicated_endpoint(), None);
        assert!(!missing.relations[0].telemetry_eligible);
    }
}

fn learned_edge(
    kind: &str,
    key: &str,
    from: &str,
    index: i32,
    to: &str,
    address: &str,
) -> NeighbourhoodEdge {
    labelled_learned_edge(kind, key, (from, index, "ignored"), to, address)
}

fn labelled_learned_edge(
    kind: &str,
    key: &str,
    (from, index, label): (&str, i32, &str),
    to: &str,
    address: &str,
) -> NeighbourhoodEdge {
    NeighbourhoodEdge::new(
        kind,
        CanonicalEdge::new(
            from.into(),
            to.into(),
            0,
            0,
            0,
            0,
            0,
            false,
            "SNMP-L2".into(),
            "inferred-segment".into(),
            "high".into(),
            index,
            label.into(),
            0,
            address.into(),
            key.into(),
            "synthetic".into(),
        ),
    )
}

#[test]
fn only_an_unambiguous_learned_peer_can_fill_an_existing_unindexed_cable() {
    let a = "bridge.example.test";
    let b = "gateway.example.test";
    let chassis = "02:ab:cd:ef:11:22";
    let nic = "02:ab:cd:ef:33:44";
    let direct = || {
        view_edge(
            "CANONICAL_TOPOLOGY",
            "cable",
            (b, 0, ""),
            (a, 0, chassis),
            "direct-physical",
            false,
        )
    };
    let learned =
        |index, id: &str, address: &str| learned_edge("ATTACHED_TO", id, a, index, b, address);
    let ports = || {
        vec![
            Binding::Physical(a.into(), 16, "port16".into(), Some(chassis.into())),
            Binding::Physical(a.into(), 17, "port17".into(), Some(chassis.into())),
            Binding::Physical(b.into(), 27, "lan1".into(), Some(nic.into())),
        ]
    };
    let build = |edges, ports| {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder.add_bindings(ports).unwrap();
        builder.reconcile(graph_pair(a, b, edges)).unwrap()
    };
    let observed = || learned(16, "learned", nic);
    let supported = build(vec![direct(), observed()], ports());
    let row = &supported.relations[0];
    assert_eq!(row.relation_id, "cable");
    assert!(row.telemetry_eligible);
    assert_eq!(
        (row.source_if_index, row.target_if_index),
        (Some(27), Some(16))
    );
    assert_eq!(row.target_if_name.as_deref(), Some("port16"));
    assert_eq!(row.source_if_name.as_deref(), Some("lan1"));
    assert!(!supported.relations[1].telemetry_eligible);
    assert_eq!(supported.world.interface_degrees[0], [1, 1]);
    assert_eq!(
        imported(&supported).finish().unwrap().interface_degrees[0],
        [1, 1]
    );

    let mut duplicate = ports();
    duplicate.push(Binding::Physical(
        b.into(),
        28,
        "lan2".into(),
        Some(nic.into()),
    ));
    let other = "switch.example.test";
    let shared = SourceGraph::from_view(TopologyView::new(
        vec![
            canonical_device(a, a),
            canonical_device(b, b),
            canonical_device(other, other),
        ],
        vec![
            direct(),
            observed(),
            learned_edge("INFERRED_TO", "other", a, 16, other, "02:ab:cd:ef:77:88"),
        ],
    ))
    .unwrap();
    let mut shared_builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    shared_builder.add_bindings(ports()).unwrap();
    let mut stale = graph_pair(a, b, vec![direct(), observed()]);
    stale.relations.get_mut("learned").unwrap().stale = true;
    let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
    builder.add_bindings(ports()).unwrap();
    for unsupported in [
        build(vec![direct()], ports()),
        build(vec![observed()], ports()),
        build(vec![direct(), observed()], duplicate),
        build(vec![direct(), learned(18, "unknown", nic)], ports()),
        build(
            vec![direct(), learned(16, "unknown", "02:ab:cd:ef:55:66")],
            ports(),
        ),
        build(
            vec![direct(), observed(), learned(17, "second", nic)],
            ports(),
        ),
        builder.reconcile(stale).unwrap(),
        shared_builder.reconcile(shared).unwrap(),
    ] {
        assert!(unsupported
            .relations
            .iter()
            .all(|row| !row.telemetry_eligible));
    }
}

// Multiple physical ports can carry the same chassis MAC. A distinct,
// current forwarding entry in each direction identifies the actual ports.
#[test]
fn reciprocal_switch_ports_bind_only_the_existing_cable() {
    let left = "ochre.example.test";
    let right = "jade.example.test";
    let leaf = "workstation.example.test";
    let a = "02:00:00:00:80:12";
    let b = "02:00:00:00:80:45";
    let c = "02:00:00:00:80:90";
    let ports = || {
        vec![
            Binding::Physical(left.into(), 31, "west".into(), Some(a.into())),
            Binding::Physical(left.into(), 32, "east".into(), Some(a.into())),
            Binding::Physical(right.into(), 41, "north".into(), Some(b.into())),
            Binding::Physical(right.into(), 42, "south".into(), Some(b.into())),
        ]
    };
    let graph = |reversed| {
        let mut ends = [(left, 0, a), (right, 0, "")];
        if reversed {
            ends.reverse();
        }
        SourceGraph::from_view(TopologyView::new(
            vec![
                canonical_device(left, left),
                canonical_device(right, right),
                canonical_device(leaf, leaf),
            ],
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "cable",
                    ends[0],
                    ends[1],
                    "direct-physical",
                    false,
                ),
                learned_edge("INFERRED_TO", "to-jade", left, 32, right, b),
                learned_edge("INFERRED_TO", "to-ochre", right, 41, left, a),
                learned_edge("ATTACHED_TO", "transit", left, 32, leaf, c),
            ],
        ))
        .unwrap()
    };
    let publish = |g, ports: Vec<Binding>| {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        for port in ports {
            builder.add_bindings(vec![port]).unwrap();
        }
        builder.reconcile(g).unwrap()
    };
    for reversed in [false, true] {
        let published = publish(graph(reversed), ports());
        let active = published
            .relations
            .iter()
            .filter(|r| r.telemetry_eligible)
            .collect::<Vec<_>>();
        assert_eq!(active.len(), 1);
        let cable = active[0];
        assert_eq!(cable.relation_id, "cable");
        let mut expected = [(Some(32), Some("east")), (Some(41), Some("north"))];
        if reversed {
            expected.reverse();
        }
        assert_eq!(
            [
                (cable.source_if_index, cable.source_if_name.as_deref()),
                (cable.target_if_index, cable.target_if_name.as_deref())
            ],
            expected
        );
        assert_eq!(published.world.interface_degrees[0], [1, 1]);
        assert_eq!(
            imported(&published).finish().unwrap().interface_degrees[0],
            [1, 1]
        );
    }
    let rejects = |scenario, g: SourceGraph, ports| {
        let mut bindings = crate::bindings::Bindings::default();
        bindings.add(ports).unwrap();
        let mut rows = g.relations.into_values().collect::<Vec<_>>();
        bindings.apply_internal(&mut rows, &g.learned_ports);
        let cable = rows.iter().find(|r| r.relation_id == "cable").unwrap();
        assert!(!cable.telemetry_eligible, "{scenario}: {cable:?}");
        assert_eq!(
            (cable.source_if_index, cable.target_if_index),
            (None, None),
            "{scenario}"
        );
    };
    let mut missing = graph(false);
    missing.learned_ports.remove("to-jade");
    rejects("missing", missing, ports());
    let mut stale = graph(false);
    stale.relations.get_mut("to-ochre").unwrap().stale = true;
    rejects("stale", stale, ports());
    let mut wrong = graph(false);
    wrong.relations.get_mut("to-jade").unwrap().target_if_name = Some(c.into());
    rejects("wrong", wrong, ports());
    let mut conflict = graph(false);
    let mut second = conflict.relations["to-ochre"].clone();
    second.source_if_index = Some(42);
    second.relation_id = "other-port".into();
    conflict.learned_ports.insert(second.relation_id.clone());
    conflict
        .relations
        .insert(second.relation_id.clone(), second);
    conflict.raw_links += 1;
    rejects("conflict", conflict, ports());
    let mut competing = graph(false);
    let mut cable = competing.relations["cable"].clone();
    cable.relation_id = "other-cable".into();
    cable.target_id = leaf.into();
    competing.relations.insert(cable.relation_id.clone(), cable);
    competing.raw_links += 1;
    rejects("competing", competing, ports());
    let mut parallel = graph(false);
    let mut second = parallel.relations["cable"].clone();
    second.relation_id = "parallel".into();
    parallel
        .relations
        .insert(second.relation_id.clone(), second);
    rejects("parallel", parallel, ports());
    let mut indexed = graph(false);
    let mut other = indexed.relations["cable"].clone();
    other.relation_id = "indexed".into();
    other.source_id = leaf.into();
    other.target_id = right.into();
    other.target_if_index = Some(41);
    indexed.relations.insert(other.relation_id.clone(), other);
    rejects("indexed", indexed, ports());
    let mut incomplete = ports();
    incomplete.remove(1);
    rejects("incomplete", graph(false), incomplete);
}

#[test]
fn unindexed_cable_conflicts_never_fall_back_to_a_chassis_address() {
    let (a, b) = ("ochre.example.test", "jade.example.test");
    let (left, right) = ("02:00:00:00:81:12", "02:00:00:00:81:45");
    let build = |label: &str, learned: Vec<NeighbourhoodEdge>| {
        let mut edges = vec![view_edge(
            "CANONICAL_TOPOLOGY",
            "cable",
            (a, 0, left),
            (b, 0, label),
            "direct-physical",
            false,
        )];
        edges.extend(learned);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(left.into())),
                Binding::Physical(b.into(), 41, "north".into(), Some(right.into())),
                Binding::Physical(b.into(), 42, "south".into(), None),
            ])
            .unwrap();
        let candidate = builder.reconcile(graph_pair(a, b, edges)).unwrap();
        let cable = &candidate.relations[0];
        assert_eq!(cable.relation_id, "cable");
        (
            cable.telemetry_eligible,
            cable.source_if_index,
            cable.target_if_index,
        )
    };
    let forward = || learned_edge("INFERRED_TO", "to-jade", a, 31, b, right);
    let reverse = || learned_edge("INFERRED_TO", "to-ochre", b, 41, a, left);

    for label in ["", "north", right] {
        assert_eq!(
            build(label, vec![forward(), reverse()]),
            (true, Some(31), Some(41)),
            "{label}"
        );
    }
    for (label, learned) in [
        ("south", vec![forward(), reverse()]),
        ("south", vec![forward()]),
        ("02:00:00:00:81:99", vec![forward(), reverse()]),
        ("south", vec![reverse()]),
        (
            "",
            vec![learned_edge(
                "INFERRED_TO",
                "wrong-mac",
                b,
                41,
                a,
                "02:00:00:00:81:99",
            )],
        ),
    ] {
        assert_eq!(build(label, learned), (false, None, None), "{label}");
    }
    // Single-sided switch forwarding corroborating the cable's peer MAC binds
    // only the peer's unique dedicated NIC and leaves the unlabelled switch unbound.
    assert_eq!(build("", vec![reverse()]), (true, Some(31), None));
    assert_eq!(build("south", vec![]), (true, Some(31), None));
}

#[test]
fn a_peer_naming_a_shared_tunnel_without_its_index_blocks_exclusive_attribution() {
    let (a, b, c) = (
        "north.example.test",
        "south.example.test",
        "west.example.test",
    );
    let peer = |key: &str, to: &str, index, name: &str| {
        NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            CanonicalEdge::new(
                a.into(),
                to.into(),
                0,
                0,
                0,
                0,
                0,
                true,
                "wireguard-derived".into(),
                "direct-logical".into(),
                "high".into(),
                index,
                name.into(),
                if to == b { 21 } else { 0 },
                if to == b { "wg-blue" } else { "" }.into(),
                key.into(),
                "synthetic".into(),
            ),
        )
    };
    for (index, name, granted, expected) in [
        (0, "wg-red", Some(Side::Both), [2, 1]),
        (99, "wg-red", None, [2, 1]),
        (0, "wg-other", Some(Side::Both), [1, 1]),
    ] {
        let graph = SourceGraph::from_view(TopologyView::new(
            [a, b, c].map(|id| canonical_device(id, id)).into(),
            vec![
                peer("complete", b, 12, "wg-red"),
                peer("partial", c, index, name),
            ],
        ))
        .unwrap();
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Tunnel(a.into(), 12, "wg-red".into()),
                Binding::Tunnel(b.into(), 21, "wg-blue".into()),
            ])
            .unwrap();
        let published = builder.reconcile(graph).unwrap();
        assert_eq!(published.relations[0].relation_id, "complete");
        assert_eq!(published.relations[0].dedicated_endpoint(), granted);
        assert_eq!(published.relations[1].dedicated_endpoint(), None);
        assert_eq!(published.world.interface_degrees[0], expected);
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
    }
}

#[test]
fn incomplete_egress_membership_never_attributes_a_router_port() {
    let build = |truncated, if_name: Option<&str>, if_index| {
        let (view, mut egress) = egress_view();
        egress.truncated = truncated;
        egress.external_nodes[1].kind = "ASN".into();
        egress.external_nodes[1].id = "asn:64513".into();
        egress.edges[1].dst_id = "asn:64513".into();
        egress.edges[1].if_name = if_name.map(str::to_owned);
        egress.edges[1].if_index = if_index;
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![Binding::Physical(
                EXT_EDGE.into(),
                2,
                "eth0".into(),
                None,
            )])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let external = published
            .relations
            .iter()
            .zip(&published.world.interface_degrees)
            .filter(|(row, _)| row.kind == "EGRESSES_TO")
            .map(|(row, degrees)| (row.target_id.clone(), row.dedicated_endpoint(), degrees[0]))
            .collect::<Vec<_>>();
        assert_eq!(external.len(), 2);
        let first = external
            .into_iter()
            .find(|(target, _, _)| target == "asn:64512")
            .unwrap();
        (first.1, first.2)
    };
    assert_eq!(build(false, Some("eth1"), Some(3)), (Some(Side::Source), 1));
    assert_eq!(build(true, Some("eth1"), Some(3)).0, None);
    assert_eq!(
        build(false, Some("uplink"), Some(2)),
        (Some(Side::Source), 2)
    );
    assert_eq!(build(false, Some("eth0"), Some(9)), (Some(Side::Source), 2));
}

#[test]
fn an_ambiguous_port_still_competes_for_its_address_and_name() {
    let (switch, host) = ("sw.example.test", "compute.example.test");
    let address = "02:12:34:56:78:9a";
    let nic = || Binding::Physical(host.into(), 6, "lan0".into(), Some(address.into()));
    let rival =
        |mac: &str| Binding::Ambiguous(host.into(), None, "lan1".into(), Some(mac.to_owned()));
    let build = |inventory: Vec<Binding>| {
        let graph = graph_pair(
            switch,
            host,
            vec![view_edge(
                "ATTACHED_TO",
                "access",
                (switch, 8, "up"),
                (host, 0, address),
                "direct-physical",
                false,
            )],
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        for binding in inventory {
            builder.add_bindings(vec![binding]).unwrap();
        }
        builder.reconcile(graph).unwrap().relations[0].target_if_index
    };
    assert_eq!(build(vec![nic(), rival("02:12:34:56:78:9b")]), Some(6));
    assert_eq!(build(vec![nic(), rival("0212.3456.789a")]), None);
    assert_eq!(build(vec![rival("0212.3456.789a"), nic()]), None);

    for (name, expected) in [("eth9", Some(Side::Source)), ("eth0", None)] {
        let (view, egress) = egress_view();
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), None),
                Binding::Ambiguous(EXT_EDGE.into(), Some(5), name.into(), None),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let wan = published
            .relations
            .iter()
            .find(|row| row.source_if_name.as_deref() == Some("eth0") && row.kind == "EGRESSES_TO")
            .unwrap();
        assert_eq!(wan.dedicated_endpoint(), expected);
    }
}

#[test]
fn another_cable_naming_the_learned_port_blocks_a_reciprocal_match() {
    let [a, b, c] = [
        "ochre.example.test",
        "jade.example.test",
        "slate.example.test",
    ];
    let (west, east, north) = (
        "02:00:00:00:82:12",
        "02:00:00:00:82:13",
        "02:00:00:00:82:45",
    );
    let cable = |id: &str, mut ends: [(&'static str, i32, &'static str); 2], reversed| {
        if reversed {
            ends.reverse();
        }
        view_edge(
            "CANONICAL_TOPOLOGY",
            id,
            ends[0],
            ends[1],
            "direct-physical",
            id == "other",
        )
    };
    let build = |(index, label): (i32, &'static str), reversed| {
        let view = TopologyView::new(
            [a, b, c].map(|id| canonical_device(id, id)).into(),
            vec![
                cable("cable", [(a, 0, ""), (b, 0, north)], false),
                cable("other", [(a, index, label), (c, 7, "")], reversed),
                learned_edge("INFERRED_TO", "to-jade", a, 31, b, north),
                learned_edge("INFERRED_TO", "to-ochre", b, 41, a, west),
            ],
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(west.into())),
                Binding::Physical(a.into(), 32, "east".into(), Some(east.into())),
                Binding::Physical(b.into(), 41, "north".into(), Some(north.into())),
            ])
            .unwrap();
        let candidate = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&candidate).finish().unwrap();
        assert_eq!(cold.relations, candidate.world.relations);
        assert_eq!(cold.relations[0].relation_id, "cable");
        assert_eq!(cold.relations[1].relation_id, "other");
        let row = &cold.relations[0];
        (
            row.telemetry_eligible,
            row.source_if_index,
            row.target_if_index,
            cold.relations[1].telemetry_eligible,
        )
    };
    for reversed in [false, true] {
        for elsewhere in [(0, east), (32, east), (32, "east"), (32, ""), (0, "")] {
            assert_eq!(
                build(elsewhere, reversed),
                (true, Some(31), Some(41), true),
                "{elsewhere:?}"
            );
        }
        for rival in [(0, west), (0, "west"), (31, ""), (31, west)] {
            assert_eq!(
                build(rival, reversed),
                (false, None, None, false),
                "{rival:?}"
            );
        }
    }
}

#[test]
fn contradictory_physical_evidence_on_one_end_withholds_the_whole_cable() {
    let [a, b, c] = [
        "ochre.example.test",
        "jade.example.test",
        "slate.example.test",
    ];
    let (left, right) = ("02:00:00:00:83:12", "02:00:00:00:83:45");
    let build = |edges: Vec<NeighbourhoodEdge>| {
        let view = TopologyView::new([a, b, c].map(|id| canonical_device(id, id)).into(), edges);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(left.into())),
                Binding::Physical(b.into(), 41, "north".into(), Some(right.into())),
                Binding::Physical(b.into(), 42, "south".into(), None),
            ])
            .unwrap();
        builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap()
    };
    for (index, label, expected) in [
        (41, right, true),
        (41, "north", true),
        (41, "unlisted", true),
        (42, right, false),
        (42, "north", false),
    ] {
        for upstream in [false, true] {
            for reversed in [false, true] {
                let mut ends = [(a, 0, left), (b, index, label)];
                if reversed {
                    ends.reverse();
                }
                let candidate = build(vec![view_edge(
                    "CANONICAL_TOPOLOGY",
                    "cable",
                    ends[0],
                    ends[1],
                    "direct-physical",
                    upstream,
                )]);
                assert_eq!(
                    candidate.relations[0].telemetry_eligible, expected,
                    "{index} {label} {upstream} {reversed}"
                );
            }
        }
    }

    let cable = |id: &str, peer, index| {
        view_edge(
            "CANONICAL_TOPOLOGY",
            id,
            (a, 0, left),
            (peer, index, ""),
            "direct-physical",
            true,
        )
    };
    let shared = build(vec![cable("first", b, 41), cable("second", c, 7)]);
    assert!(shared.relations.iter().all(|row| !row.telemetry_eligible));
    assert_eq!(shared.world.interface_degrees, [[2, 1], [2, 1]]);
    let cold = imported(&shared).finish().unwrap();
    assert!(cold.relations.iter().all(|row| !row.telemetry_eligible));
}

#[test]
fn indexed_learned_ports_stay_distinct_through_the_writer_key() {
    use dgraph_topology::{EdgeKind, EdgeWrite};

    let (a, b) = ("ochre.example.test", "jade.example.test");
    let (left, right) = ("02:00:00:00:84:12", "02:00:00:00:84:45");
    let write = |kind, from: &str, name: &str, index, to: &str, address: &str| {
        EdgeWrite::mapper_evidence(from, to, kind, "SNMP-L2", "inferred-segment")
            .with_interfaces(name, index, address, 0)
    };
    // The graph holds one edge per link key and the latest write replaces it.
    let publish = |writes: &[EdgeWrite]| {
        let stored: std::collections::BTreeMap<String, &EdgeWrite> = writes
            .iter()
            .chain(writes)
            .map(|write| (write.link_key(), write))
            .collect();
        let mut edges = vec![view_edge(
            "CANONICAL_TOPOLOGY",
            "cable",
            (a, 0, left),
            (b, 0, ""),
            "direct-physical",
            false,
        )];
        edges.extend(stored.into_iter().map(|(key, write)| {
            labelled_learned_edge(
                write.kind().as_str(),
                &key,
                (write.source(), write.if_index_ab(), write.if_name_ab()),
                write.target(),
                write.if_name_ba(),
            )
        }));
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(left.into())),
                Binding::Physical(a.into(), 32, "east".into(), Some(left.into())),
                Binding::Physical(b.into(), 41, "north".into(), Some(right.into())),
            ])
            .unwrap();
        let candidate = builder.reconcile(graph_pair(a, b, edges)).unwrap();
        let cable = candidate
            .relations
            .iter()
            .find(|row| row.relation_id == "cable")
            .unwrap();
        (cable.telemetry_eligible, cable.source_if_index)
    };
    for (kind, name) in [
        (EdgeKind::AttachedTo, ""),
        (EdgeKind::AttachedTo, "port"),
        (EdgeKind::InferredTo, ""),
        (EdgeKind::InferredTo, "port"),
    ] {
        let reports = [31, 32].map(|index| write(kind, a, name, index, b, right));
        let reverse = write(kind, b, "", 41, a, left);
        assert_eq!(
            publish(&[reports[0].clone(), reverse.clone()]),
            (true, Some(31))
        );
        for order in [[0, 1], [1, 0]] {
            let [first, second] = order.map(|i| reports[i].clone());
            assert_eq!(publish(&[first, second, reverse.clone()]), (false, None));
        }
    }
}

#[test]
fn an_egress_target_atlas_does_not_draw_still_shares_the_router_port() {
    use dgraph_topology::EgressClaim;

    let claim = |target: &str, if_name: Option<&str>, if_index| EgressClaim {
        src_id: EXT_EDGE.into(),
        dst_id: target.into(),
        if_name: if_name.map(str::to_owned),
        if_index,
    };
    let build = |rival: Option<EgressClaim>| {
        let (view, mut egress) = egress_view();
        egress.claims = [
            claim("asn:64512", Some("eth0"), Some(2)),
            claim("asn:64512", Some("eth1"), Some(3)),
        ]
        .into_iter()
        .chain(rival)
        .collect();
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![Binding::Physical(
                EXT_EDGE.into(),
                2,
                "eth0".into(),
                None,
            )])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let wan = |relations: &[RelationRow]| {
            let rows: Vec<_> = relations
                .iter()
                .filter(|row| row.kind == "EGRESSES_TO")
                .collect();
            assert_eq!(rows.len(), 2);
            assert_eq!(rows[0].source_if_name.as_deref(), Some("eth0"));
            rows[0].dedicated_endpoint()
        };
        let cold = imported(&published).finish().unwrap();
        assert_eq!(wan(&cold.relations), wan(&published.relations));
        wan(&published.relations)
    };
    let prefix = "198.51.100.0/24";
    for unrelated in [
        None,
        Some(claim(prefix, Some("eth7"), Some(7))),
        Some(claim(prefix, None, None)),
    ] {
        assert_eq!(build(unrelated), Some(Side::Source));
    }
    for rival in [
        claim(prefix, Some("eth0"), Some(2)),
        claim(prefix, Some("eth0"), None),
        claim(prefix, None, Some(2)),
        claim("vantage:probe", Some("uplink"), Some(2)),
    ] {
        assert_eq!(build(Some(rival)), None);
    }
}

#[test]
fn a_tunnel_hub_counts_each_peer_once_across_index_and_name_claims() {
    let hub = "north.example.test";
    let peers: Vec<_> = (0..4).map(|i| format!("peer{i}.example.test")).collect();
    let claims = [(12, "wg-red"), (12, ""), (0, "wg-red"), (99, "wg-red")];
    let edges = peers.iter().zip(claims).map(|(peer, (index, name))| {
        NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            CanonicalEdge::new(
                hub.into(),
                peer.clone(),
                0,
                0,
                0,
                0,
                0,
                false,
                "wireguard-derived".into(),
                "direct-logical".into(),
                "high".into(),
                index,
                name.into(),
                0,
                String::new(),
                peer.clone(),
                "synthetic".into(),
            ),
        )
    });
    let view = TopologyView::new(
        std::iter::once(hub)
            .chain(peers.iter().map(String::as_str))
            .map(|id| canonical_device(id, id))
            .collect(),
        edges.collect(),
    );
    let published = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .reconcile(SourceGraph::from_view(view).unwrap())
        .unwrap();
    let expected = [[4, 0], [2, 0], [0, 0], [3, 0]];
    assert_eq!(published.world.interface_degrees, expected);
    assert_eq!(
        imported(&published).finish().unwrap().interface_degrees,
        expected
    );
}

#[test]
fn a_conflicting_report_withholds_every_report_it_coalesces_with() {
    let (a, b) = ("ochre.example.test", "jade.example.test");
    let right = "02:00:00:00:86:45";
    let build = |reports: Vec<NeighbourhoodEdge>| {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(b.into(), 41, "north".into(), Some(right.into())),
                Binding::Physical(b.into(), 42, "south".into(), None),
                Binding::Tunnel(a.into(), 12, "wg-red".into()),
                Binding::Tunnel(b.into(), 21, "wg-blue".into()),
                Binding::Tunnel(b.into(), 22, "wg-green".into()),
                Binding::Guest(b.into(), 71, "tap7".into(), a.into()),
            ])
            .unwrap();
        let published = builder.reconcile(graph_pair(a, b, reports)).unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.relations.len(), 1);
        cold.relations[0].telemetry_eligible
    };
    // Relation IDs decide the order in which equal reports coalesce.
    let keys = [["first", "second"], ["second", "first"]];
    let report = |kind, id, local, remote, class, reversed| {
        let mut ends = [(a, 31, local), (b, 41, remote)];
        if reversed {
            ends.reverse();
        }
        view_edge(kind, id, ends[0], ends[1], class, true)
    };
    for [one, two] in keys {
        for reversed in [false, true] {
            let cables = |local, remote| {
                build(vec![
                    report(
                        "CANONICAL_TOPOLOGY",
                        one,
                        "",
                        right,
                        "direct-physical",
                        false,
                    ),
                    report(
                        "CANONICAL_TOPOLOGY",
                        two,
                        local,
                        remote,
                        "direct-physical",
                        reversed,
                    ),
                ])
            };
            assert!(cables("", "north"));
            assert!(cables("", "unlisted"));
            assert!(!cables("", "south"));
            assert!(!cables("uplink", "south"));
        }
        let attachments = |remote| {
            build(vec![
                report("ATTACHED_TO", one, "", right, "direct-physical", false),
                report("ATTACHED_TO", two, "", remote, "direct-physical", false),
            ])
        };
        assert!(attachments("north"));
        assert!(!attachments("south"));

        let guests = |name| {
            let placement = |id, name| {
                view_edge(
                    "HOSTED_ON",
                    id,
                    (a, 1, ""),
                    (b, 71, name),
                    "hosted-virtual",
                    false,
                )
            };
            build(vec![placement(one, "tap7"), placement(two, name)])
        };
        assert!(guests(""));
        assert!(!guests("tap8"));

        let tunnels = |name: &str| {
            let peer = |id: &str, name: &str| {
                NeighbourhoodEdge::new(
                    "CANONICAL_TOPOLOGY",
                    CanonicalEdge::new(
                        a.into(),
                        b.into(),
                        0,
                        0,
                        0,
                        0,
                        0,
                        true,
                        "wireguard-derived".into(),
                        "direct-logical".into(),
                        "high".into(),
                        12,
                        "wg-red".into(),
                        21,
                        name.into(),
                        id.into(),
                        "synthetic".into(),
                    ),
                )
            };
            build(vec![peer(one, "wg-blue"), peer(two, name)])
        };
        assert!(tunnels("wg-blue"));
        assert!(!tunnels("wg-green"));
    }
}

#[test]
fn an_undrawn_egress_target_withholds_an_internal_link_on_its_port() {
    use dgraph_topology::EgressClaim;

    let peer = "peer.example.test";
    let nic = "02:00:00:00:87:02";
    let build = |link: NeighbourhoodEdge, claims: Vec<EgressClaim>, truncated| {
        let (_, mut egress) = egress_view();
        egress.claims = claims.into_iter().collect();
        egress.truncated = truncated;
        let view = TopologyView::new(
            [EXT_EDGE, peer].map(|id| canonical_device(id, id)).into(),
            vec![link],
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), Some(nic.into())),
                Binding::Physical(EXT_EDGE.into(), 3, "eth1".into(), None),
                Binding::Guest(EXT_EDGE.into(), 2, "eth0".into(), peer.into()),
                Binding::Tunnel(EXT_EDGE.into(), 2, "eth0".into()),
                Binding::Tunnel(peer.into(), 21, "wg-blue".into()),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.relations.len(), 3);
        let link = cold
            .relations
            .iter()
            .find(|row| row.relation_id == "link")
            .unwrap();
        (
            link.telemetry_eligible,
            published
                .positions
                .iter()
                .map(|row| (row.device_id.clone(), row.x, row.y))
                .collect::<Vec<_>>(),
        )
    };
    let claim = |target: &str, if_name: Option<&str>, if_index| EgressClaim {
        src_id: EXT_EDGE.into(),
        dst_id: target.into(),
        if_name: if_name.map(str::to_owned),
        if_index,
    };
    let link = |kind, class, (index, name), reversed| {
        let mut ends = [(peer, 9, "p9"), (EXT_EDGE, index, name)];
        if reversed {
            ends.reverse();
        }
        view_edge(kind, "link", ends[0], ends[1], class, true)
    };
    let cable = |port, reversed| link("CANONICAL_TOPOLOGY", "direct-physical", port, reversed);
    let tunnel = || {
        NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            CanonicalEdge::new(
                peer.into(),
                EXT_EDGE.into(),
                0,
                0,
                0,
                0,
                0,
                true,
                "wireguard-derived".into(),
                "direct-logical".into(),
                "high".into(),
                21,
                "wg-blue".into(),
                2,
                "eth0".into(),
                "link".into(),
                "synthetic".into(),
            ),
        )
    };
    let links = || {
        vec![
            cable((2, ""), false),
            cable((2, ""), true),
            cable((2, "eth0"), false),
            cable((0, "eth0"), false),
            cable((0, nic), true),
            link("ATTACHED_TO", "direct-physical", (0, nic), false),
            link("HOSTED_ON", "hosted-virtual", (0, ""), false),
            tunnel(),
        ]
    };
    let prefix = "198.51.100.0/24";
    let drawn = || claim("asn:64512", Some("eth0"), Some(2));
    let elsewhere = || claim(prefix, Some("eth1"), Some(3));
    let rival = || claim(prefix, Some("eth0"), Some(2));
    for (i, link) in links().into_iter().enumerate() {
        let (eligible, drawing) = build(link.clone(), vec![drawn(), elsewhere()], false);
        assert!(eligible, "{i}");
        assert_eq!(
            build(link, vec![drawn(), rival()], false),
            (false, drawing),
            "{i}"
        );
    }
    let port = || cable((2, ""), false);
    for unrelated in [claim(prefix, Some("eth1"), None), claim(prefix, None, None)] {
        assert!(build(port(), vec![drawn(), unrelated], false).0);
    }
    for shared in [
        claim(prefix, None, Some(2)),
        claim(prefix, Some("eth0"), None),
        claim(prefix, Some("eth0"), Some(9)),
        claim("vantage:probe", Some("uplink"), Some(2)),
    ] {
        assert!(
            !build(port(), vec![drawn(), shared.clone()], false).0,
            "{shared:?}"
        );
    }
    assert!(!build(port(), vec![drawn(), rival()], true).0);
}

#[test]
fn learned_ports_must_agree_on_the_unindexed_end_of_a_cable() {
    let [a, b, c] = [
        "ochre.example.test",
        "jade.example.test",
        "slate.example.test",
    ];
    let (left, right) = ("02:00:00:00:88:12", "02:00:00:00:88:45");
    let build = |near, rival_port, reports: &[(&str, i32)], reversed| {
        let cable = |id, port, peer, index| {
            let mut ends = [(a, port, ""), (peer, index, "")];
            if reversed {
                ends.reverse();
            }
            view_edge(
                "CANONICAL_TOPOLOGY",
                id,
                ends[0],
                ends[1],
                "direct-physical",
                true,
            )
        };
        let mut edges = vec![
            cable("cable", near, b, 41),
            cable("other", rival_port, c, 7),
        ];
        edges.extend(reports.iter().enumerate().map(|(i, &(from, port))| {
            let (to, address) = if from == a { (b, right) } else { (a, left) };
            learned_edge("INFERRED_TO", &format!("seen{i}"), from, port, to, address)
        }));
        let view = TopologyView::new([a, b, c].map(|id| canonical_device(id, id)).into(), edges);
        let published = Builder::new("synthetic-layout".into(), 16)
            .unwrap()
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        [0, 1].map(|i| cold.relations[i].telemetry_eligible)
    };
    for reversed in [false, true] {
        for (near, rival, reports, expected) in [
            (0, 32, &[(a, 31)][..], [true, true]),
            (0, 32, &[(a, 31), (b, 41)], [true, true]),
            (0, 31, &[(a, 31)], [false, false]),
            (0, 31, &[(a, 31), (a, 32)], [false, false]),
            (0, 33, &[(a, 31), (a, 32)], [false, true]),
            (0, 33, &[(b, 41), (b, 42)], [false, true]),
            (0, 33, &[(b, 42)], [false, true]),
            (31, 33, &[(a, 31), (a, 32)], [true, true]),
        ] {
            assert_eq!(
                build(near, rival, reports, reversed),
                expected,
                "{near} {rival} {reports:?} {reversed}"
            );
        }
    }
}

#[test]
fn a_drawn_egress_and_an_internal_link_never_both_measure_one_port() {
    use dgraph_topology::EgressClaim;

    let peer = "peer.example.test";
    let build = |(index, name): (i32, &str), wan: (Option<&str>, Option<i64>), truncated| {
        let (_, mut egress) = egress_view();
        egress.edges.truncate(1);
        egress.edges[0].if_name = wan.0.map(str::to_owned);
        egress.edges[0].if_index = wan.1;
        egress.truncated = truncated;
        egress.claims = [EgressClaim {
            src_id: EXT_EDGE.into(),
            dst_id: "asn:64512".into(),
            if_name: egress.edges[0].if_name.clone(),
            if_index: wan.1,
        }]
        .into();
        let view = TopologyView::new(
            [EXT_EDGE, peer].map(|id| canonical_device(id, id)).into(),
            vec![view_edge(
                "CANONICAL_TOPOLOGY",
                "cable",
                (EXT_EDGE, index, name),
                (peer, 9, "p9"),
                "direct-physical",
                true,
            )],
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), None),
                Binding::Physical(EXT_EDGE.into(), 3, "eth1".into(), None),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.relations.len(), 2);
        // The router end is measured when the row is granted and its port has one claim.
        let mut measured = [false; 2];
        for (row, degrees) in cold.relations.iter().zip(&cold.interface_degrees) {
            let slot = usize::from(row.kind == "EGRESSES_TO");
            measured[slot] = row.telemetry_eligible && degrees[0] == 1;
        }
        measured
    };
    let eth0 = (Some("eth0"), Some(2));
    assert_eq!(build((3, ""), eth0, false), [true, true]);
    assert_eq!(
        build((3, "eth1"), (Some("eth0"), None), false),
        [true, true]
    );
    assert_eq!(build((2, ""), (Some("eth1"), Some(3)), false), [true, true]);
    for (cable, wan) in [
        ((2, ""), eth0),
        ((2, "eth0"), eth0),
        ((0, "eth0"), eth0),
        ((3, "eth0"), eth0),
        ((2, ""), (Some("eth0"), Some(9))),
        ((2, ""), (Some("eth0"), None)),
        ((2, "uplink"), (Some("uplink"), None)),
        ((2, ""), (None, Some(2))),
    ] {
        for truncated in [false, true] {
            assert_eq!(
                build(cable, wan, truncated),
                [false, false],
                "{cable:?} {wan:?}"
            );
        }
    }
}

fn measured_ends(world: &crate::model::WorldState) -> Vec<(String, [bool; 2])> {
    // WorldFlow measures an allowed end of a granted row when its degree is one,
    // and a tunnel only when both of its ends qualify.
    world
        .relations
        .iter()
        .zip(&world.interface_degrees)
        .map(|(row, degrees)| {
            let allowed = match row.dedicated_endpoint() {
                Some(Side::Both) => [true, true],
                Some(Side::Source) => [true, false],
                Some(Side::Target) => [false, true],
                None => [row.kind == "CANONICAL_TOPOLOGY"; 2],
            };
            let indexed = [row.source_if_index, row.target_if_index].map(|v| v.is_some());
            let ends = [0, 1]
                .map(|i| row.telemetry_eligible && allowed[i] && indexed[i] && degrees[i] == 1);
            let tunnel = row.dedicated_endpoint() == Some(Side::Both);
            let ends = if tunnel && ends != [true; 2] {
                [false; 2]
            } else {
                ends
            };
            (row.relation_id.clone(), ends)
        })
        .collect()
}

#[test]
fn an_index_with_several_owners_is_never_measured_from_any_evidence() {
    let (a, b) = ("ochre.example.test", "jade.example.test");
    let (left, right) = ("02:00:00:00:89:11", "02:00:00:00:89:17");
    let contested = |index, name: &str| Binding::Ambiguous(a.into(), index, name.into(), None);
    let remote = || Binding::Physical(b.into(), 17, "north".into(), Some(right.into()));
    let build = |edges: Vec<NeighbourhoodEdge>, pages: Vec<Vec<Binding>>| {
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        for page in pages {
            builder.add_bindings(page).unwrap();
        }
        let published = builder.reconcile(graph_pair(a, b, edges)).unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        measured_ends(&cold)
            .into_iter()
            .map(|(_, ends)| ends)
            .collect::<Vec<_>>()
    };
    let cable = |id: &str, near: (i32, &'static str), upstream, reversed| {
        let mut ends = [(a, near.0, near.1), (b, 0, right)];
        if reversed {
            ends.reverse();
        }
        view_edge(
            "CANONICAL_TOPOLOGY",
            id,
            ends[0],
            ends[1],
            "direct-physical",
            upstream,
        )
    };
    let owners = || vec![contested(Some(11), "east"), contested(Some(11), "west")];
    for (upstream, reversed) in [(false, false), (true, false), (false, true), (true, true)] {
        let row = || vec![cable("cable", (11, ""), upstream, reversed)];
        for pages in [
            vec![owners(), vec![remote()]],
            vec![vec![remote()], owners()],
        ] {
            assert_eq!(build(row(), pages), [[false; 2]], "{upstream} {reversed}");
        }
        let unnamed = vec![vec![contested(None, ""), remote()]];
        assert_eq!(build(row(), unnamed), [[true; 2]], "{upstream} {reversed}");
    }
    assert_eq!(
        build(
            vec![cable("cable", (11, ""), true, false)],
            vec![owners(), vec![contested(None, ""), remote()]]
        ),
        [[false; 2]]
    );
    for [indexed, partial] in [["first", "second"], ["second", "first"]] {
        let reports = || {
            vec![
                cable(indexed, (11, "east"), true, false),
                cable(partial, (0, "east"), true, true),
            ]
        };
        assert_eq!(
            build(reports(), vec![vec![remote()], owners()]),
            [[false; 2]]
        );
        assert_eq!(build(reports(), vec![vec![remote()]]), [[true; 2]]);
    }

    let nic = |index| Binding::Physical(a.into(), index, "east".into(), Some(left.into()));
    let guest = || Binding::Guest(a.into(), 11, "tap7".into(), b.into());
    let attachment =
        |kind, class, name| view_edge(kind, "link", (b, 3, ""), (a, 0, name), class, false);
    for (link, binding) in [
        (
            attachment("ATTACHED_TO", "direct-physical", left),
            &(|| nic(11)) as &dyn Fn() -> Binding,
        ),
        (attachment("HOSTED_ON", "hosted-virtual", ""), &guest),
    ] {
        for (rival, measured) in [(12, true), (11, false)] {
            for reversed in [false, true] {
                let mut pages = vec![vec![binding()], vec![contested(Some(rival), "other")]];
                if reversed {
                    pages.reverse();
                }
                assert_eq!(build(vec![link.clone()], pages), [[false, measured]]);
            }
        }
    }

    let invalid = Builder::new("synthetic-layout".into(), 16)
        .unwrap()
        .add_bindings(vec![contested(Some(0), "east")]);
    assert!(invalid.is_err());
}

#[test]
fn internal_links_never_both_claim_a_port_that_one_of_them_only_names() {
    let [first, second, host] = [
        "ochre.example.test",
        "jade.example.test",
        "compute.example.test",
    ];
    let address = "02:00:00:00:90:07";
    type End = (&'static str, i32, &'static str);
    let attachment = |id, from: End, index, name| {
        view_edge(
            "ATTACHED_TO",
            id,
            from,
            (host, index, name),
            "direct-physical",
            false,
        )
    };
    let cable = |id, from: End, index, name, reversed| {
        let mut ends = [from, (host, index, name)];
        if reversed {
            ends.reverse();
        }
        view_edge(
            "CANONICAL_TOPOLOGY",
            id,
            ends[0],
            ends[1],
            "direct-physical",
            true,
        )
    };
    let build = |edges: Vec<NeighbourhoodEdge>| {
        let view = TopologyView::new(
            [first, second, host]
                .map(|id| canonical_device(id, id))
                .into(),
            edges,
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(host.into(), 7, "eth0".into(), Some(address.into())),
                Binding::Physical(host.into(), 8, "eth1".into(), None),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        measured_ends(&cold)
    };
    let of = |measured: &[(String, [bool; 2])], id: &str| {
        measured.iter().find(|(key, _)| key == id).unwrap().1
    };

    let bound = |id| attachment(id, (first, 3, "p3"), 0, address);
    for [id, rival] in [["a", "b"], ["b", "a"]] {
        for (index, name, measured) in [
            (0, "eth0", false),
            (7, "", false),
            (7, "eth0", false),
            (8, "eth0", false),
            (8, address, false),
            (7, "eth1", false),
            (8, "eth1", true),
            (8, "unlisted", true),
            (0, "eth1", true),
            (8, "", true),
            (0, "", true),
        ] {
            let links = build(vec![
                bound(id),
                attachment(rival, (second, 4, "p4"), index, name),
            ]);
            assert_eq!(links.len(), 2);
            assert_eq!(of(&links, id), [false, measured], "{index} {name}");
            assert_eq!(of(&links, rival), [false; 2], "{index} {name}");
            for reversed in [false, true] {
                let links = build(vec![
                    bound(id),
                    cable(rival, (second, 4, "p4"), index, name, reversed),
                ]);
                assert_eq!(links.len(), 2);
                assert_eq!(of(&links, id), [false, measured], "{index} {name}");
                let [near, far] = of(&links, rival);
                let (switch_end, host_end) = if reversed { (far, near) } else { (near, far) };
                let contradictory = [(8, "eth0"), (8, address), (7, "eth1")];
                let agrees = !contradictory.contains(&(index, name));
                assert_eq!(switch_end, agrees, "{index} {name}");
                assert_eq!(host_end, agrees && index == 8, "{index} {name}");
            }
        }
    }

    let explicit = || cable("cable", (second, 4, "p4"), 7, "", false);
    assert_eq!(of(&build(vec![explicit()]), "cable"), [true, true]);
    let named = attachment("named", (first, 3, "p3"), 0, "eth0");
    let links = build(vec![explicit(), named]);
    assert!(links.iter().all(|(_, ends)| !ends[1]));

    let coalesced = build(vec![bound("a"), attachment("b", (first, 3, ""), 7, "eth0")]);
    assert_eq!(coalesced, [("a".to_owned(), [false, true])]);
    let repeated = build(vec![
        bound("a"),
        attachment("b", (first, 3, "p3"), 0, "eth0"),
    ]);
    assert_eq!(repeated.len(), 2);
    assert_eq!(of(&repeated, "a"), [false, true]);

    let trunk = attachment("access", (second, 4, "p4"), 0, "eth1");
    let links = build(vec![explicit(), trunk]);
    assert_eq!(of(&links, "cable"), [true, true]);

    let chassis = "02:00:00:00:90:99";
    let links = build(vec![
        cable("one", (first, 3, chassis), 7, "", false),
        cable("two", (first, 0, chassis), 8, "", false),
    ]);
    assert_eq!(of(&links, "one"), [true, true]);
    assert_eq!(of(&links, "two"), [false, true]);
}

#[test]
fn a_coalesced_contradiction_still_claims_the_port_its_label_names() {
    let [first, second, host] = [
        "ochre.example.test",
        "jade.example.test",
        "compute.example.test",
    ];
    let cable = |id: &str, reversed, (index, name): (i32, &'static str), from, port| {
        let mut ends = [(from, port, ""), (host, index, name)];
        if reversed {
            ends.reverse();
        }
        view_edge(
            "CANONICAL_TOPOLOGY",
            id,
            ends[0],
            ends[1],
            "direct-physical",
            true,
        )
    };
    let address = "02:00:00:00:91:07";
    // Relation IDs decide which of two equal reports survives coalescing.
    for [one, two] in [["first", "second"], ["second", "first"]] {
        for reversed in [false, true] {
            for (label, measured) in [("eth0", false), ("eth1", true), ("unlisted", true)] {
                let view = TopologyView::new(
                    [first, second, host]
                        .map(|id| canonical_device(id, id))
                        .into(),
                    vec![
                        view_edge(
                            "ATTACHED_TO",
                            "access",
                            (first, 3, ""),
                            (host, 0, address),
                            "direct-physical",
                            false,
                        ),
                        cable(one, false, (8, ""), second, 4),
                        cable(two, reversed, (8, label), second, 4),
                    ],
                );
                let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
                builder
                    .add_bindings(vec![
                        Binding::Physical(host.into(), 7, "eth0".into(), Some(address.into())),
                        Binding::Physical(host.into(), 8, "eth1".into(), None),
                    ])
                    .unwrap();
                let published = builder
                    .reconcile(SourceGraph::from_view(view).unwrap())
                    .unwrap();
                let cold = imported(&published).finish().unwrap();
                assert_eq!(cold.relations, published.world.relations);
                let ends = measured_ends(&cold);
                assert_eq!(ends.len(), 2);
                assert_eq!(ends[0], ("access".to_owned(), [false, measured]), "{label}");
                assert_eq!(ends[1].1, [measured; 2], "{label}");
            }
        }
    }
}

#[test]
fn a_learned_report_whose_label_names_another_port_grants_nothing() {
    let [a, b, leaf] = [
        "ochre.example.test",
        "jade.example.test",
        "workstation.example.test",
    ];
    let (left, right) = ("02:00:00:00:92:12", "02:00:00:00:92:45");
    // The spare address leaves each chassis address unique, so a discarded
    // report could otherwise fall back to the chassis address alone.
    let spare = "02:00:00:00:92:99";
    let build = |forward: Option<&str>, reverse: Option<&str>, station: &str, reversed| {
        let mut ends = [(a, 0, left), (b, 0, right)];
        if reversed {
            ends.reverse();
        }
        let mut edges = vec![
            view_edge(
                "CANONICAL_TOPOLOGY",
                "cable",
                ends[0],
                ends[1],
                "direct-physical",
                true,
            ),
            labelled_learned_edge("ATTACHED_TO", "transit", (a, 33, station), leaf, spare),
        ];
        edges.extend(forward.map(|label| {
            labelled_learned_edge("INFERRED_TO", "to-jade", (a, 31, label), b, right)
        }));
        edges.extend(reverse.map(|label| {
            labelled_learned_edge("ATTACHED_TO", "to-ochre", (b, 41, label), a, left)
        }));
        let view = TopologyView::new(
            [a, b, leaf].map(|id| canonical_device(id, id)).into(),
            edges,
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(left.into())),
                Binding::Physical(a.into(), 32, "east".into(), Some(spare.into())),
                Binding::Physical(b.into(), 41, "north".into(), Some(right.into())),
                Binding::Physical(b.into(), 42, "south".into(), None),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        let row = &cold.relations[0];
        assert_eq!(row.relation_id, "cable");
        let mut ports = [row.source_if_index, row.target_if_index];
        if reversed {
            ports.reverse();
        }
        (row.telemetry_eligible, ports)
    };
    let bound = (true, [Some(31), Some(41)]);
    let withheld = (false, [None, None]);
    for reversed in [false, true] {
        for (forward, reverse, expected) in [
            (Some("west"), Some("north"), bound),
            (Some("unlisted"), Some(""), bound),
            (Some("west"), None, bound),
            (None, Some("north"), bound),
            (Some("east"), Some("north"), withheld),
            (Some(spare), Some("north"), withheld),
            (Some("west"), Some("south"), withheld),
            (Some("east"), None, withheld),
            (None, Some("south"), withheld),
        ] {
            assert_eq!(
                build(forward, reverse, "", reversed),
                expected,
                "{forward:?} {reverse:?} {reversed}"
            );
        }
        assert_eq!(build(Some("west"), Some("north"), "west", reversed), bound);
    }
}

#[test]
fn an_egress_read_without_a_drawable_target_still_claims_its_router_port() {
    use std::convert::Infallible;
    use std::time::Duration;

    use dgraph_topology::{EgressClaim, EgressTopologyResult};

    let peer = "peer.example.test";
    let read = |claims: Vec<EgressClaim>, truncated| {
        let (_, mut result) = egress_view();
        result.external_nodes.clear();
        result.edges.clear();
        result.claims = claims.into_iter().collect();
        result.truncated = truncated;
        crate::runtime()
            .unwrap()
            .block_on(crate::async_read::read_egress(
                Duration::from_secs(5),
                std::future::ready(Ok::<EgressTopologyResult, Infallible>(result)),
            ))
            .expect("a completed read is kept")
    };
    assert!(read(vec![], true).truncated);

    let publish = |claim: Option<(Option<&str>, Option<i64>)>| {
        let egress = read(
            claim
                .into_iter()
                .map(|(name, if_index)| EgressClaim {
                    src_id: EXT_EDGE.into(),
                    dst_id: "vantage:probe".into(),
                    if_name: name.map(str::to_owned),
                    if_index,
                })
                .collect(),
            false,
        );
        let view = TopologyView::new(
            [EXT_EDGE, peer].map(|id| canonical_device(id, id)).into(),
            vec![view_edge(
                "CANONICAL_TOPOLOGY",
                "cable",
                (EXT_EDGE, 2, ""),
                (peer, 9, "p9"),
                "direct-physical",
                true,
            )],
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), None),
                Binding::Physical(EXT_EDGE.into(), 3, "eth1".into(), None),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        assert_eq!(published.positions.len(), 2);
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        measured_ends(&cold)
    };
    let cable = |ends| [("cable".to_owned(), ends)];
    for unrelated in [None, Some((Some("eth1"), Some(3))), Some((None, None))] {
        assert_eq!(publish(unrelated), cable([true; 2]));
    }
    for shared in [
        (Some("eth0"), Some(2)),
        (Some("eth0"), None),
        (None, Some(2)),
    ] {
        assert_eq!(publish(Some(shared)), cable([false; 2]), "{shared:?}");
    }
}

#[test]
fn two_one_sided_reports_of_one_remote_port_bind_neither_cable() {
    let [a, b, c] = [
        "ochre.example.test",
        "jade.example.test",
        "slate.example.test",
    ];
    let [left, other, nic, spare] = [
        "02:00:00:00:93:12",
        "02:00:00:00:93:13",
        "02:00:00:00:93:45",
        "02:00:00:00:93:46",
    ];
    type End = (&'static str, i32, &'static str);
    let cable = |id, mut ends: [End; 2], reversed| {
        if reversed {
            ends.reverse();
        }
        view_edge(
            "CANONICAL_TOPOLOGY",
            id,
            ends[0],
            ends[1],
            "direct-physical",
            true,
        )
    };
    let build = |mut edges: Vec<NeighbourhoodEdge>, rotate| {
        edges.rotate_left(rotate);
        let view = TopologyView::new([a, b, c].map(|id| canonical_device(id, id)).into(), edges);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(left.into())),
                Binding::Physical(c.into(), 51, "east".into(), Some(other.into())),
                Binding::Physical(b.into(), 27, "lan1".into(), Some(nic.into())),
                Binding::Physical(b.into(), 28, "lan2".into(), Some(spare.into())),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        let ends = measured_ends(&cold);
        [("one", a), ("two", c)].map(|(id, near)| {
            let at = ends.iter().position(|(key, _)| key == id).unwrap();
            let mut measured = ends[at].1;
            if cold.relations[at].source_id != near {
                measured.reverse();
            }
            measured
        })
    };
    let seen = |id, from, index, address| learned_edge("INFERRED_TO", id, from, index, b, address);
    for reversed in [false, true] {
        for rotate in [0, 1, 2] {
            let links = |far: End, second: End, address| {
                build(
                    vec![
                        cable("one", [(a, 0, left), (b, 0, "")], reversed),
                        cable("two", [second, far], !reversed),
                        seen("seen-one", a, 31, nic),
                        seen("seen-two", c, 51, address),
                    ],
                    rotate,
                )
            };
            let open = (b, 0, "");
            let switch = (c, 0, other);
            assert_eq!(links(open, switch, nic), [[false; 2]; 2]);
            assert_eq!(links(open, (c, 51, ""), nic), [[false; 2]; 2]);
            assert_eq!(links((b, 27, ""), switch, nic), [[false; 2]; 2]);
            assert_eq!(links(open, switch, spare), [[true; 2]; 2]);
            assert_eq!(links((b, 28, ""), switch, nic), [[true; 2]; 2]);
        }
    }
}

#[test]
fn an_egress_claim_the_display_omits_still_withholds_the_internal_port() {
    use dgraph_topology::{EgressClaim, EgressTopologyResult};

    let [one, two] = ["peer-1.example.test", "peer-2.example.test"];
    let claim = |target: &str, (name, if_index): (Option<&str>, Option<i64>)| EgressClaim {
        src_id: EXT_EDGE.into(),
        dst_id: target.into(),
        if_name: name.map(str::to_owned),
        if_index,
    };
    let publish = |claims: Vec<EgressClaim>, display: Option<EgressTopologyResult>| {
        let cable = |id, index, peer| {
            view_edge(
                "CANONICAL_TOPOLOGY",
                id,
                (EXT_EDGE, index, ""),
                (peer, 9, "p9"),
                "direct-physical",
                true,
            )
        };
        let view = TopologyView::new(
            [EXT_EDGE, one, two]
                .map(|id| canonical_device(id, id))
                .into(),
            vec![cable("shared", 2, one), cable("spare", 4, two)],
        )
        .with_egress_claims(claims);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(
                [(2, "eth0"), (3, "eth1"), (4, "eth2")]
                    .map(|(index, name)| {
                        Binding::Physical(EXT_EDGE.into(), index, name.into(), None)
                    })
                    .into(),
            )
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, display).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        let mut internal = Vec::new();
        for row in &published.positions {
            if [EXT_EDGE, one, two].contains(&row.device_id.as_str()) {
                internal.push((row.device_id.clone(), row.x, row.y));
            }
        }
        assert_eq!(internal.len(), 3);
        let ends = measured_ends(&cold);
        let end = |id: &str| {
            ends.iter()
                .find(|(key, _)| key == id)
                .map(|(_, ends)| *ends)
        };
        let wan = ends
            .iter()
            .filter(|(id, _)| id.starts_with("ext:"))
            .map(|(_, ends)| ends[0])
            .collect::<Vec<_>>();
        (end("shared").unwrap(), end("spare").unwrap(), wan, internal)
    };
    // The display draws the second upstream, on eth1, with or without its cap.
    let drawn = claim("asn:64512", (Some("eth1"), Some(3)));
    let display = |truncated| {
        let (_, mut egress) = egress_view();
        egress.edges.remove(0);
        egress.claims = [drawn.clone()].into();
        egress.truncated = truncated;
        Some(egress)
    };
    let displays = || {
        [
            (None, vec![]),
            (display(true), vec![false]),
            (display(false), vec![true]),
        ]
    };
    let (.., geometry) = publish(vec![], None);
    for (egress, wan) in displays() {
        assert_eq!(
            publish(vec![drawn.clone()], egress),
            ([true; 2], [true; 2], wan, geometry.clone())
        );
    }
    for port in [
        (Some("eth0"), Some(2)),
        (Some("eth0"), None),
        (None, Some(2)),
    ] {
        for (egress, wan) in displays() {
            let (shared, spare, upstream, drawing) =
                publish(vec![drawn.clone(), claim("asn:64999", port)], egress);
            assert!(!shared[0], "{port:?}");
            assert_eq!(spare, [true; 2], "{port:?}");
            assert_eq!(upstream, wan, "{port:?}");
            assert_eq!(drawing, geometry, "{port:?}");
        }
    }
}

#[test]
fn a_learned_port_claim_survives_the_cable_it_cannot_bind() {
    let [a, b, c, leaf] = [
        "ochre.example.test",
        EXT_EDGE,
        "slate.example.test",
        "workstation.example.test",
    ];
    let [left, other, nic, spare] = [
        "02:00:00:00:94:12",
        "02:00:00:00:94:13",
        "02:00:00:00:94:45",
        "02:00:00:00:94:46",
    ];
    let indexed =
        |id, from, to| view_edge("CANONICAL_TOPOLOGY", id, from, to, "direct-physical", true);
    let cable = |id, from, to| indexed(id, (from, 0, ""), (to, 0, ""));
    let cables = || vec![cable("one", a, b), cable("two", b, c)];
    let seen =
        |id, from, index, to, address| learned_edge("INFERRED_TO", id, from, index, to, address);
    // Returns whether the WAN link and an attachment measure router ports 27 and 28.
    let build = |mut edges: Vec<NeighbourhoodEdge>, wan_port: i64, reversed| {
        let attached = if wan_port == 27 { spare } else { nic };
        edges.push(view_edge(
            "ATTACHED_TO",
            "access",
            (leaf, 0, ""),
            (b, 0, attached),
            "direct-physical",
            false,
        ));
        if reversed {
            edges.reverse();
        }
        let count = edges.len();
        let (_, mut egress) = egress_view();
        egress.edges.truncate(1);
        egress.edges[0].if_name = Some(if wan_port == 27 { "lan1" } else { "lan2" }.into());
        egress.edges[0].if_index = Some(wan_port);
        let view = TopologyView::new(
            [a, b, c, leaf].map(|id| canonical_device(id, id)).into(),
            edges,
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 31, "west".into(), Some(left.into())),
                Binding::Physical(c.into(), 51, "east".into(), Some(other.into())),
                Binding::Physical(b.into(), 27, "lan1".into(), Some(nic.into())),
                Binding::Physical(b.into(), 28, "lan2".into(), Some(spare.into())),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.relations.len(), count + 1);
        let mut ports = [false; 2];
        for (row, (id, ends)) in cold.relations.iter().zip(measured_ends(&cold)) {
            if row.kind == "EGRESSES_TO" {
                ports[usize::from(wan_port != 27)] = ends[0];
            } else if id == "access" {
                ports[usize::from(wan_port == 27)] = ends[1];
            } else if ["one", "two"].contains(&id.as_str()) {
                assert_eq!(ends, [false; 2], "{id}");
            }
        }
        ports
    };
    for reversed in [false, true] {
        for wan_port in [27, 28] {
            assert_eq!(build(cables(), wan_port, reversed), [true; 2]);
            for reports in [
                vec![seen("seen-a", a, 31, b, nic), seen("seen-c", c, 51, b, nic)],
                vec![
                    seen("seen-a", b, 27, a, left),
                    seen("seen-c", b, 27, c, other),
                ],
                vec![seen("seen-a", b, 27, a, left)],
                vec![seen("seen-a", a, 31, b, nic)],
            ] {
                let mut edges = cables();
                edges.extend(reports);
                assert_eq!(build(edges, wan_port, reversed), [false, true]);
            }
            let mut edges = cables();
            edges.push(seen("station", b, 27, leaf, "02:00:00:00:94:77"));
            assert_eq!(build(edges, wan_port, reversed), [true; 2]);

            // The address places the cable on 28 while the report says 27.
            for flip in [false, true] {
                let mut ends = [(a, 31, ""), (b, 0, spare)];
                if flip {
                    ends.reverse();
                }
                let edges = vec![
                    indexed("one", ends[0], ends[1]),
                    seen("seen-a", b, 27, a, left),
                ];
                assert_eq!(build(edges, wan_port, reversed), [false; 2], "{flip}");
            }
            let settled = || indexed("settled", (a, 31, ""), (b, 29, ""));
            let report = || seen("seen-a", b, 27, a, left);
            assert_eq!(
                build(vec![settled(), report()], wan_port, reversed),
                [true; 2]
            );
            let parallel = indexed("parallel", (a, 34, ""), (b, 0, ""));
            assert_eq!(
                build(vec![settled(), parallel, report()], wan_port, reversed),
                [false, true]
            );
        }
    }
}

#[test]
fn parallel_cables_do_not_place_a_switch_on_a_third_port() {
    let [a, b, c] = [
        "ochre.example.test",
        "jade.example.test",
        "slate.example.test",
    ];
    let nic = "02:00:00:00:95:29";
    let build = |edges: Vec<NeighbourhoodEdge>| {
        let view = TopologyView::new([a, b, c].map(|id| canonical_device(id, id)).into(), edges);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![Binding::Physical(
                b.into(),
                29,
                "lan3".into(),
                Some(nic.into()),
            )])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        measured_ends(&cold)
            .into_iter()
            .filter(|(id, _)| id != "seen")
            .collect::<Vec<_>>()
    };
    let cable =
        |id, from, to| view_edge("CANONICAL_TOPOLOGY", id, from, to, "direct-physical", true);
    let seen = || learned_edge("INFERRED_TO", "seen", a, 33, b, nic);
    let onward = || cable("onward", (b, 29, ""), (c, 51, ""));
    let measured = |ids: &[&str]| {
        ids.iter()
            .map(|id| (id.to_string(), [true; 2]))
            .collect::<Vec<_>>()
    };
    let parallel = || {
        vec![
            cable("first", (a, 31, ""), (b, 27, "")),
            cable("second", (a, 32, ""), (b, 28, "")),
            onward(),
        ]
    };
    let ids = ["first", "onward", "second"];
    assert_eq!(build(parallel()), measured(&ids));
    for rotate in 0..4 {
        let mut edges = parallel();
        edges.push(seen());
        edges.rotate_left(rotate);
        assert_eq!(build(edges), measured(&ids), "{rotate}");
    }
    let single = vec![cable("first", (a, 33, ""), (b, 0, "")), onward(), seen()];
    assert!(build(single).iter().all(|(_, ends)| *ends == [false; 2]));
}

#[test]
fn transit_past_an_indexed_cable_end_claims_no_port() {
    let [a, b, c] = [
        "ochre.example.test",
        "jade.example.test",
        "slate.example.test",
    ];
    let [left, far, other] = [
        "02:00:00:00:96:33",
        "02:00:00:00:96:51",
        "02:00:00:00:96:77",
    ];
    let cable =
        |id, from, to| view_edge("CANONICAL_TOPOLOGY", id, from, to, "direct-physical", true);
    let seen =
        |id, from, index, to, address| learned_edge("INFERRED_TO", id, from, index, to, address);
    let build = |mut edges: Vec<NeighbourhoodEdge>, reversed: bool| {
        edges.push(cable("ab", (a, 31, ""), (b, 27, "")));
        edges.push(cable("bc", (b, 28, ""), (c, 52, "")));
        if reversed {
            edges.reverse();
        }
        let view = TopologyView::new([a, b, c].map(|id| canonical_device(id, id)).into(), edges);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(a.into(), 33, "west".into(), Some(left.into())),
                Binding::Physical(c.into(), 51, "east".into(), Some(far.into())),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        let ends = measured_ends(&cold);
        ["ab", "ac", "bc"].map(|id| ends.iter().find(|(key, _)| key == id).unwrap().1)
    };
    let indexed = || vec![cable("ac", (a, 33, ""), (c, 51, ""))];
    let reciprocal = || {
        vec![
            cable("ac", (a, 0, left), (c, 0, far)),
            seen("seen-c", a, 33, c, far),
            seen("seen-a", c, 51, a, left),
        ]
    };
    let forward = || seen("transit-b", a, 33, b, other);
    let reverse = || seen("transit-a", b, 28, a, other);
    let [yes, no] = [[true; 2], [false; 2]];
    for reversed in [false, true] {
        for links in [indexed(), reciprocal()] {
            for transit in [
                vec![],
                vec![forward()],
                vec![reverse()],
                vec![forward(), reverse()],
            ] {
                let edges = [links.clone(), transit].concat();
                assert_eq!(build(edges, reversed), [yes; 3]);
            }
        }
        // A second cable without a port on the reporting side may be the one learned.
        for (second, transit, expected) in [
            (((a, 0, ""), (b, 29, "")), forward(), [yes, no, yes]),
            (((a, 0, ""), (b, 29, "")), reverse(), [yes; 3]),
            (((a, 34, ""), (b, 0, "")), reverse(), [yes, yes, no]),
            (((a, 34, ""), (b, 0, "")), forward(), [yes; 3]),
        ] {
            let mut edges = indexed();
            edges.extend([cable("second", second.0, second.1), transit]);
            assert_eq!(build(edges, reversed), expected, "{second:?}");
        }
    }
}

#[test]
fn a_coalesced_tunnel_report_still_claims_the_interface_it_names() {
    let [hub, near, far, outer] = [
        "jade.example.test",
        "ochre.example.test",
        "slate.example.test",
        "umber.example.test",
    ];
    type End = (&'static str, i32, &'static str);
    let peer = |id: &str, (from, from_index, from_name): End, (to, to_index, to_name): End| {
        NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            CanonicalEdge::new(
                from.into(),
                to.into(),
                0,
                0,
                0,
                0,
                0,
                true,
                "wireguard-derived".into(),
                "direct-logical".into(),
                "high".into(),
                from_index,
                from_name.into(),
                to_index,
                to_name.into(),
                id.into(),
                "synthetic".into(),
            ),
        )
    };
    let blue = (21, "wg-blue");
    // Each granted hub port, with the links claiming its hub end and its far end.
    type Grants = Vec<(i32, [u32; 2])>;
    type Case = (Vec<(i32, &'static str)>, i32, Grants, [bool; 2]);
    let exclusive = || vec![(21, [1, 1]), (22, [1, 1])];
    let cases: [Case; 7] = [
        (vec![blue], 34, exclusive(), [true, true]),
        (
            vec![blue],
            33,
            vec![(21, [1, 1]), (22, [1, 2])],
            [true, false],
        ),
        (vec![blue, blue], 34, exclusive(), [true, true]),
        (vec![blue, (21, "")], 34, exclusive(), [true, true]),
        (vec![blue, (0, "wg-blue")], 34, exclusive(), [true, true]),
        (vec![blue, (21, "wg-green")], 34, vec![], [false, false]),
        (
            vec![blue, (0, "wg-green")],
            34,
            vec![(21, [1, 2]), (22, [2, 1])],
            [false, false],
        ),
    ];
    for ids in [["a", "b"], ["b", "a"]] {
        for reversed in [false, true] {
            for (reports, far_port, granted, expected) in &cases {
                let mut edges: Vec<_> = reports
                    .iter()
                    .zip(ids)
                    .enumerate()
                    .map(|(i, (&(index, name), id))| {
                        let ends = [(near, 12, "wg-red"), (hub, index, name)];
                        // Reports of one link can run in either direction.
                        if reversed == (i == 0) {
                            peer(id, ends[1], ends[0])
                        } else {
                            peer(id, ends[0], ends[1])
                        }
                    })
                    .collect();
                edges.push(peer("rival", (hub, 22, "wg-green"), (far, 33, "wg-red")));
                edges.push(peer("outer", (outer, 0, ""), (far, *far_port, "")));
                let view = TopologyView::new(
                    [hub, near, far, outer]
                        .map(|id| canonical_device(id, id))
                        .into(),
                    edges,
                );
                let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
                builder
                    .add_bindings(vec![
                        Binding::Tunnel(near.into(), 12, "wg-red".into()),
                        Binding::Tunnel(hub.into(), 21, "wg-blue".into()),
                        Binding::Tunnel(hub.into(), 22, "wg-green".into()),
                        Binding::Tunnel(far.into(), 33, "wg-red".into()),
                        Binding::Tunnel(far.into(), 34, "wg-blue".into()),
                    ])
                    .unwrap();
                let published = builder
                    .reconcile(SourceGraph::from_view(view).unwrap())
                    .unwrap();
                let cold = imported(&published).finish().unwrap();
                assert_eq!(cold.relations, published.world.relations);
                assert_eq!(cold.interface_degrees, published.world.interface_degrees);
                let mut grants = Vec::new();
                let mut measured = [false; 2];
                for ((row, &degrees), (_, ends)) in cold
                    .relations
                    .iter()
                    .zip(&cold.interface_degrees)
                    .zip(measured_ends(&cold))
                {
                    let (mut degrees, mut ends) = (degrees, ends);
                    let mut port = row.source_if_index;
                    if row.target_id == hub {
                        port = row.target_if_index;
                        degrees.reverse();
                        ends.reverse();
                    } else if row.source_id != hub {
                        continue;
                    }
                    if row.dedicated_endpoint() == Some(Side::Both) {
                        grants.push((port.unwrap(), degrees));
                    }
                    for (seen, index) in measured.iter_mut().zip([21, 22]) {
                        *seen |= ends[0] && port == Some(index);
                    }
                }
                grants.sort_unstable();
                let case = format!("{reports:?} {far_port} {reversed}");
                assert_eq!(&grants, granted, "{case}");
                assert_eq!(&measured, expected, "{case}");
            }
        }
    }
}

#[test]
fn an_egress_index_no_port_can_have_never_matches_by_name_alone() {
    use dgraph_topology::EgressClaim;

    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Rival {
        None,
        Cable,
        Wan,
    }
    // Whether the egress on eth0 is granted, then the measured links on eth0
    // and on the unrelated eth1.
    let build = |index: Option<i64>, rival: Rival| {
        let (_, mut egress) = egress_view();
        egress.edges.truncate(2);
        egress.edges[0].if_index = index;
        if rival == Rival::Wan {
            let mut node = egress.external_nodes[0].clone();
            node.id = "asn:64513".into();
            node.asn = Some(64513);
            egress.external_nodes.push(node);
            let mut edge = egress.edges[0].clone();
            edge.dst_id = "asn:64513".into();
            edge.if_index = Some(2);
            egress.edges.push(edge);
        }
        egress.claims = egress
            .edges
            .iter()
            .map(|edge| EgressClaim {
                src_id: edge.src_id.clone(),
                dst_id: edge.dst_id.clone(),
                if_name: edge.if_name.clone(),
                if_index: edge.if_index,
            })
            .collect();
        let port = if rival == Rival::Cable { 2 } else { 4 };
        let view = TopologyView::new(
            [EXT_CORE, EXT_EDGE]
                .map(|id| canonical_device(id, id))
                .into(),
            vec![view_edge(
                "CANONICAL_TOPOLOGY",
                "cable",
                (EXT_EDGE, port, ""),
                (EXT_CORE, 9, "p9"),
                "direct-physical",
                true,
            )],
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), None),
                Binding::Physical(EXT_EDGE.into(), 3, "eth1".into(), None),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, Some(egress)).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        let wan = cold
            .relations
            .iter()
            .find(|row| {
                row.target_id == "asn:64512" && row.source_if_name.as_deref() == Some("eth0")
            })
            .expect("the egress link stays published");
        let (mut eth0, mut eth1) = (0, false);
        for (row, (id, ends)) in cold.relations.iter().zip(measured_ends(&cold)) {
            let router_end = ends[usize::from(row.source_id != EXT_EDGE)];
            if row.source_if_name.as_deref() == Some("eth1") {
                eth1 = router_end;
            } else if id != "cable" || port == 2 {
                eth0 += usize::from(router_end);
            }
        }
        (wan.dedicated_endpoint(), eth0, eth1)
    };
    for index in [None, Some(2)] {
        assert_eq!(
            build(index, Rival::None),
            (Some(Side::Source), 1, true),
            "{index:?}"
        );
    }
    for index in [0, -1, i64::MIN, i64::from(i32::MAX) + 1, (1 << 32) + 2, 9] {
        assert_eq!(build(Some(index), Rival::None), (None, 0, true), "{index}");
    }
    for index in [None, Some(2), Some(0), Some(-1), Some((1 << 32) + 2)] {
        for rival in [Rival::Cable, Rival::Wan] {
            let (_, eth0, eth1) = build(index, rival);
            assert_eq!((eth0, eth1), (0, true), "{index:?} {rival:?}");
        }
    }
}

#[test]
fn an_egress_name_with_several_owners_withholds_internal_links_on_each() {
    use dgraph_topology::EgressClaim;

    let [one, two] = ["peer-1.example.test", "peer-2.example.test"];
    let [address, other] = ["02:00:00:00:95:12", "02:00:00:00:95:13"];
    let unindexed = || Binding::Ambiguous(EXT_EDGE.into(), None, "eth0".into(), Some(other.into()));
    let indexed = || Binding::Physical(EXT_EDGE.into(), 5, "eth0".into(), Some(other.into()));
    let links = || {
        let cable = |from, to| {
            view_edge(
                "CANONICAL_TOPOLOGY",
                "link",
                from,
                to,
                "direct-physical",
                true,
            )
        };
        [
            cable((EXT_EDGE, 2, ""), (one, 9, "p9")),
            cable((one, 9, "p9"), (EXT_EDGE, 2, "")),
            cable((EXT_EDGE, 2, "eth0"), (one, 9, "p9")),
            cable((one, 9, "p9"), (EXT_EDGE, 2, "eth0")),
            view_edge(
                "ATTACHED_TO",
                "link",
                (one, 9, "p9"),
                (EXT_EDGE, 0, address),
                "direct-physical",
                false,
            ),
        ]
    };
    // Inventory has no port 7, so the label may still name either owner.
    let unconfirmed = || {
        let ends = [(EXT_EDGE, 7, "eth0"), (one, 9, "p9")];
        [ends, [ends[1], ends[0]]].map(|[from, to]| {
            view_edge(
                "CANONICAL_TOPOLOGY",
                "link",
                from,
                to,
                "direct-physical",
                true,
            )
        })
    };
    // Whether the router end of the link on port 2 and of the cable on port 4
    // are measured.
    let build = |link: NeighbourhoodEdge, rival, wan: Option<(&str, Option<i64>)>, drawn| {
        let mut claims = BTreeSet::new();
        let mut display = None;
        if let Some((name, index)) = wan {
            let target = if drawn { "asn:64512" } else { "asn:64999" };
            claims.insert(EgressClaim {
                src_id: EXT_EDGE.into(),
                dst_id: target.into(),
                if_name: Some(name.into()),
                if_index: index,
            });
            if drawn {
                let (_, mut egress) = egress_view();
                egress.edges.truncate(1);
                egress.edges[0].if_name = Some(name.into());
                egress.edges[0].if_index = index;
                egress.claims = claims.clone();
                display = Some(egress);
            }
        }
        let spare = view_edge(
            "CANONICAL_TOPOLOGY",
            "spare",
            (EXT_EDGE, 4, ""),
            (two, 9, "p9"),
            "direct-physical",
            true,
        );
        let view = TopologyView::new(
            [EXT_EDGE, one, two]
                .map(|id| canonical_device(id, id))
                .into(),
            vec![link, spare],
        )
        .with_egress_claims(claims);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Physical(EXT_EDGE.into(), 2, "eth0".into(), Some(address.into())),
                Binding::Physical(EXT_EDGE.into(), 4, "eth2".into(), None),
                rival,
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, display).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        let ends = measured_ends(&cold);
        assert!(ends
            .iter()
            .all(|(id, ends)| !id.starts_with("ext:") || *ends == [false; 2]));
        ["link", "spare"].map(|id| {
            let at = ends.iter().position(|(key, _)| key == id).unwrap();
            ends[at].1[usize::from(cold.relations[at].source_id != EXT_EDGE)]
        })
    };
    for link in links() {
        assert_eq!(build(link, unindexed(), None, false), [true; 2]);
    }
    for link in unconfirmed() {
        assert_eq!(build(link, indexed(), None, false), [true; 2]);
    }
    for drawn in [false, true] {
        for link in unconfirmed() {
            assert_eq!(
                build(link, indexed(), Some(("eth0", Some(5))), drawn),
                [false, true],
                "{drawn}"
            );
        }
        for link in links() {
            for index in [None, Some(0), Some(9)] {
                assert_eq!(
                    build(link.clone(), unindexed(), Some(("eth0", index)), drawn),
                    [false, true],
                    "{index:?} {drawn}"
                );
            }
            assert_eq!(
                build(link.clone(), indexed(), Some(("eth0", None)), drawn),
                [false, true],
                "{drawn}"
            );
            // Inventory confirms the WAN is on the other port of that name.
            assert_eq!(
                build(link.clone(), indexed(), Some(("eth0", Some(5))), drawn),
                [true; 2],
                "{drawn}"
            );
            assert_eq!(
                build(link, unindexed(), Some(("eth9", None)), drawn),
                [true; 2],
                "{drawn}"
            );
        }
    }
}

#[test]
fn a_link_naming_a_tunnel_without_its_index_withholds_a_cable_on_that_index() {
    use dgraph_topology::EgressClaim;

    let [one, far] = ["peer-1.example.test", "peer-2.example.test"];
    let oriented = |kind: [&str; 3], ends: [(&str, i32, &str); 2], reversed: bool| {
        let [from, to] = if reversed { [ends[1], ends[0]] } else { ends };
        let [id, class, protocol] = kind;
        NeighbourhoodEdge::new(
            "CANONICAL_TOPOLOGY",
            CanonicalEdge::new(
                from.0.into(),
                to.0.into(),
                0,
                0,
                0,
                0,
                0,
                true,
                protocol.into(),
                class.into(),
                "high".into(),
                from.1,
                from.2.into(),
                to.1,
                to.2.into(),
                id.into(),
                "synthetic".into(),
            ),
        )
    };
    // Whether the router end of the cable on port 12 is measured.
    let build = |flipped: [bool; 2], tunnel: Option<&str>, wan: Option<(&str, bool)>| {
        let mut edges = vec![oriented(
            ["cable", "direct-physical", "lldp"],
            [(EXT_EDGE, 12, ""), (one, 9, "p9")],
            flipped[0],
        )];
        edges.extend(tunnel.map(|name| {
            oriented(
                ["tunnel", "direct-logical", "wireguard-derived"],
                [(EXT_EDGE, 0, name), (far, 33, "wg-far")],
                flipped[1],
            )
        }));
        let (mut claims, mut display) = (BTreeSet::new(), None);
        if let Some((name, drawn)) = wan {
            claims.insert(EgressClaim {
                src_id: EXT_EDGE.into(),
                dst_id: if drawn { "asn:64512" } else { "asn:64999" }.into(),
                if_name: Some(name.into()),
                if_index: None,
            });
            if drawn {
                let (_, mut egress) = egress_view();
                egress.edges.truncate(1);
                egress.edges[0].if_name = Some(name.into());
                egress.edges[0].if_index = None;
                egress.claims = claims.clone();
                display = Some(egress);
            }
        }
        let view = TopologyView::new(
            [EXT_EDGE, one, far]
                .map(|id| canonical_device(id, id))
                .into(),
            edges,
        )
        .with_egress_claims(claims);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder
            .add_bindings(vec![
                Binding::Tunnel(EXT_EDGE.into(), 12, "wg-red".into()),
                Binding::Tunnel(EXT_EDGE.into(), 14, "wg-blue".into()),
                Binding::Tunnel(far.into(), 33, "wg-far".into()),
            ])
            .unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view_with_egress(view, display).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        let mut cable = None;
        for (row, (id, ends)) in cold.relations.iter().zip(measured_ends(&cold)) {
            if id == "cable" {
                cable = Some(ends[usize::from(row.source_id != EXT_EDGE)]);
            } else {
                assert_eq!(row.dedicated_endpoint(), None, "{id}");
            }
        }
        cable.unwrap()
    };
    for flipped in [[false, false], [false, true], [true, false], [true, true]] {
        assert!(build(flipped, None, None));
        assert!(!build(flipped, Some("wg-red"), None), "{flipped:?}");
        for other in ["wg-blue", "wg-none"] {
            assert!(build(flipped, Some(other), None), "{other} {flipped:?}");
        }
        for drawn in [false, true] {
            assert!(!build(flipped, None, Some(("wg-red", drawn))), "{drawn}");
            assert!(build(flipped, None, Some(("wg-blue", drawn))), "{drawn}");
        }
    }
}

#[test]
fn physical_lldp_colon_hex_alias_coalesces_only_when_corroborated_on_same_anchor() {
    let [a, b] = ["anchor.example.test", "remote.example.test"];
    // "Port 1" -> 50:6f:72:74:20:31 (even first byte, looks like a unicast MAC)
    // "eth0.1" -> 65:74:68:30:2e:31 (odd first byte, multicast bit set)
    let port1_plain = "Port 1";
    let port1_hex = "50:6f:72:74:20:31";
    let eth_plain = "eth0.1";
    let eth_hex = "65:74:68:30:2e:31";
    let cable = |id: &str, from: (&str, i32, &str), to: (&str, i32, &str), stale: bool| {
        let mut edge = view_edge("CANONICAL_TOPOLOGY", id, from, to, "direct-physical", true);
        if stale {
            edge = edge.with_stale(true);
        }
        edge
    };
    let build = |edges: Vec<NeighbourhoodEdge>, inventory: Vec<Binding>| {
        let view = TopologyView::new([a, b].map(|id| canonical_device(id, id)).into(), edges);
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder.add_bindings(inventory).unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        (published, cold)
    };

    // Coalesces both even-byte and odd-byte 6-char printable ASCII aliases regardless
    // of report order, relation ID order, orientation, or stale old hex report.
    for (plain, hex) in [(port1_plain, port1_hex), (eth_plain, eth_hex)] {
        for ids in [["a-hex", "b-plain"], ["z-hex", "a-plain"]] {
            for swap_hex in [false, true] {
                for hex_stale in [false, true] {
                    let hex_ends = if swap_hex {
                        ((b, 0, hex), (a, 5, "p5"))
                    } else {
                        ((a, 5, "p5"), (b, 0, hex))
                    };
                    let mut edges = vec![
                        cable(ids[0], hex_ends.0, hex_ends.1, hex_stale),
                        cable(ids[1], (a, 5, "p5"), (b, 0, plain), false),
                    ];
                    for reverse_order in [false, true] {
                        if reverse_order {
                            edges.reverse();
                        }
                        let (published, cold) = build(edges.clone(), vec![]);
                        assert_eq!(
                            cold.relations.len(),
                            1,
                            "{plain} {ids:?} {swap_hex} {hex_stale}"
                        );
                        let row = &cold.relations[0];
                        assert!(row.telemetry_eligible);
                        assert!(!row.stale);
                        assert_eq!(row.relation_id, ids[1]);
                        assert_eq!(row.target_if_name.as_deref(), Some(plain));
                        assert_eq!(cold.interface_degrees, vec![[1, 0]]);
                        assert_eq!(published.world.interface_degrees, vec![[1, 0]]);
                    }
                }
            }
        }
    }

    // Incremental reconcile from a persisted world that previously held only the
    // legacy hex edge coalesces cleanly once the plain report arrives, without
    // invalidating the layout, and matches cold reload exactly.
    let (initial, _) = build(
        vec![cable("a-old-hex", (a, 5, "p5"), (b, 0, port1_hex), false)],
        vec![],
    );
    let next_view = TopologyView::new(
        [a, b].map(|id| canonical_device(id, id)).into(),
        vec![
            cable("a-old-hex", (a, 5, "p5"), (b, 0, port1_hex), false),
            cable("z-new-plain", (a, 5, "p5"), (b, 0, port1_plain), false),
        ],
    );
    let incremental = imported(&initial)
        .reconcile(SourceGraph::from_view(next_view).unwrap())
        .unwrap();
    assert_eq!(incremental.relations.len(), 1);
    assert_eq!(incremental.relations[0].relation_id, "z-new-plain");
    assert_eq!(
        incremental.relations[0].target_if_name.as_deref(),
        Some(port1_plain)
    );
    assert_eq!(incremental.world.interface_degrees, vec![[1, 0]]);
    assert_eq!(incremental.positions, initial.positions);
    let incremental_cold = imported(&incremental).finish().unwrap();
    assert_eq!(incremental_cold.relations, incremental.world.relations);
    assert_eq!(
        incremental_cold.interface_degrees,
        incremental.world.interface_degrees
    );

    // Stale plain report must NEVER corroborate an active hex report.
    let (_, stale_plain) = build(
        vec![
            cable("live-hex", (a, 5, "p5"), (b, 0, port1_hex), false),
            cable("stale-plain", (a, 5, "p5"), (b, 0, port1_plain), true),
        ],
        vec![],
    );
    assert_eq!(stale_plain.relations.len(), 2);
    assert_eq!(stale_plain.interface_degrees, vec![[2, 0], [2, 0]]);

    // Parallel links on distinct anchor indices never coalesce.
    let (_, parallel) = build(
        vec![
            cable("link-5", (a, 5, "p5"), (b, 0, port1_hex), false),
            cable("link-6", (a, 6, "p6"), (b, 0, port1_plain), false),
        ],
        vec![],
    );
    assert_eq!(parallel.relations.len(), 2);
    assert_eq!(parallel.interface_degrees, vec![[1, 0], [1, 0]]);

    // Separate unindexed controller observation never coalesces or creates a false attachment,
    // even when an indexed pair between the same devices coalesces.
    let (_, unindexed) = build(
        vec![
            cable("unindexed-hex", (a, 0, ""), (b, 0, port1_hex), false),
            cable("unindexed-plain", (a, 0, ""), (b, 0, port1_plain), false),
        ],
        vec![],
    );
    assert_eq!(unindexed.relations.len(), 2);

    let (_, mixed_unindexed) = build(
        vec![
            cable("controller-hex", (a, 0, ""), (b, 0, port1_hex), false),
            cable("indexed-hex", (a, 5, "p5"), (b, 0, port1_hex), false),
            cable("indexed-plain", (a, 5, "p5"), (b, 0, port1_plain), false),
        ],
        vec![],
    );
    assert_eq!(mixed_unindexed.relations.len(), 2);
    assert_eq!(
        mixed_unindexed
            .relations
            .iter()
            .map(|row| (row.relation_id.as_str(), row.target_if_name.as_deref()))
            .collect::<Vec<_>>(),
        vec![
            ("controller-hex", Some(port1_hex)),
            ("indexed-plain", Some(port1_plain)),
        ]
    );
    assert_eq!(mixed_unindexed.interface_degrees, vec![[0, 0], [1, 0]]);

    // Hyphenated or non-printable 6-byte hex labels are not printable colon-hex aliases.
    for non_alias in ["50-6f-72-74-20-31", "00:6f:72:74:20:31"] {
        let (_, rejected) = build(
            vec![
                cable("hex-bad", (a, 5, "p5"), (b, 0, non_alias), false),
                cable("plain", (a, 5, "p5"), (b, 0, port1_plain), false),
            ],
            vec![],
        );
        assert_eq!(rejected.relations.len(), 2, "{non_alias}");
    }

    // Remote index conflict must not coalesce.
    let (_, index_conflict) = build(
        vec![
            cable("hex-7", (a, 5, "p5"), (b, 7, port1_hex), false),
            cable("plain-8", (a, 5, "p5"), (b, 8, port1_plain), false),
        ],
        vec![],
    );
    assert_eq!(index_conflict.relations.len(), 2);
    assert_eq!(index_conflict.interface_degrees, vec![[2, 1], [2, 1]]);

    // One agreeing plain report cannot outvote another report or inventory that
    // places the same remote label on a different index.
    let plain_8_stale = [false, true].map(|stale| {
        (
            vec![
                ("hex", 0, port1_hex, false),
                ("plain-7", 7, port1_plain, false),
                ("plain-8", 8, port1_plain, stale),
            ],
            true,
        )
    });
    let hex_disagreement = (
        vec![
            ("hex-7", 7, port1_hex, false),
            ("hex-8", 8, port1_hex, false),
            ("plain", 0, port1_plain, false),
        ],
        false,
    );
    let inventory_disagreement = (
        vec![
            ("hex", 0, port1_hex, false),
            ("plain-8", 8, port1_plain, false),
        ],
        true,
    );
    for (reports, inventory_names_port_7) in plain_8_stale
        .into_iter()
        .chain([hex_disagreement, inventory_disagreement])
    {
        for reversed in [false, true] {
            let mut edges: Vec<_> = reports
                .iter()
                .map(|&(id, index, label, stale)| cable(id, (a, 5, "p5"), (b, index, label), stale))
                .collect();
            if reversed {
                edges.reverse();
            }
            let inventory = inventory_names_port_7
                .then(|| Binding::Physical(b.into(), 7, port1_plain.into(), None));
            let (_, cold) = build(edges, inventory.into_iter().collect());
            let published: Vec<_> = cold
                .relations
                .iter()
                .map(|row| {
                    (
                        row.relation_id.as_str(),
                        row.target_if_index.unwrap_or(0),
                        row.target_if_name.as_deref().unwrap(),
                        row.stale,
                    )
                })
                .collect();
            assert_eq!(published, reports);
        }
    }

    // A report that names the anchor without indexing it still disagrees about
    // the remote index, and must not take its anchor index from the hex report.
    for swapped in [false, true] {
        for stale in [false, true] {
            for reversed in [false, true] {
                let mut ends = ((a, 0, "p5"), (b, 8, port1_plain));
                if swapped {
                    ends = (ends.1, ends.0);
                }
                let mut edges = vec![
                    cable("hex", (a, 5, "p5"), (b, 0, port1_hex), false),
                    cable("plain-7", (a, 5, "p5"), (b, 7, port1_plain), false),
                    cable("reciprocal-8", ends.0, ends.1, stale),
                ];
                if reversed {
                    edges.reverse();
                }
                let (_, cold) = build(edges, vec![]);
                let published: Vec<_> = cold
                    .relations
                    .iter()
                    .map(|row| {
                        let source = (row.source_if_index, row.source_if_name.as_deref());
                        let target = (row.target_if_index, row.target_if_name.as_deref());
                        let (near, far) = if row.source_id == a {
                            (source, target)
                        } else {
                            (target, source)
                        };
                        (row.relation_id.as_str(), near, far)
                    })
                    .collect();
                assert_eq!(
                    published,
                    [
                        ("hex", (Some(5), Some("p5")), (None, Some(port1_hex))),
                        (
                            "plain-7",
                            (Some(5), Some("p5")),
                            (Some(7), Some(port1_plain))
                        ),
                        (
                            "reciprocal-8",
                            (None, Some("p5")),
                            (Some(8), Some(port1_plain))
                        ),
                    ],
                    "swapped={swapped} stale={stale} reversed={reversed}"
                );
            }
        }
    }

    // Inventory that gives one port both the label and the matching address
    // indexes only the hex report, which still coalesces with the plain one.
    for ids in [["a-hex", "b-plain"], ["z-hex", "a-plain"]] {
        let (_, same_port) = build(
            vec![
                cable(ids[0], (a, 5, "p5"), (b, 0, port1_hex), false),
                cable(ids[1], (a, 5, "p5"), (b, 0, port1_plain), false),
            ],
            vec![Binding::Physical(
                b.into(),
                7,
                port1_plain.into(),
                Some(port1_hex.into()),
            )],
        );
        assert_eq!(same_port.relations.len(), 1);
        let row = &same_port.relations[0];
        assert_eq!(row.relation_id, ids[1]);
        assert_eq!(row.target_if_index, Some(7));
        assert_eq!(row.target_if_name.as_deref(), Some(port1_plain));
        assert_eq!(same_port.interface_degrees, vec![[1, 1]]);
    }

    // Inventory MAC claim on a real NIC blocks treating the hex string as an alias.
    let (_, mac_claim) = build(
        vec![
            cable("hex", (a, 5, "p5"), (b, 0, port1_hex), false),
            cable("plain", (a, 5, "p5"), (b, 0, port1_plain), false),
        ],
        vec![
            Binding::Physical(b.into(), 9, "nic9".into(), Some(port1_hex.into())),
            Binding::Physical(b.into(), 7, port1_plain.into(), None),
        ],
    );
    assert_eq!(mac_claim.relations.len(), 2);

    // Ambiguous inventory MAC or name claim blocks alias coalescing.
    for ambiguous in [
        Binding::Ambiguous(b.into(), None, "other".into(), Some(port1_hex.into())),
        Binding::Ambiguous(b.into(), None, port1_plain.into(), None),
    ] {
        let (_, blocked) = build(
            vec![
                cable("hex", (a, 5, "p5"), (b, 0, port1_hex), false),
                cable("plain", (a, 5, "p5"), (b, 0, port1_plain), false),
            ],
            vec![ambiguous],
        );
        assert_eq!(blocked.relations.len(), 2);
    }
}

#[test]
fn corroborated_peer_nic_binds_only_peer_side_without_mapping_multi_occupant_trunk() {
    let [sw, ap, client_a, client_b] = [
        "switch.example.test",
        "ap.example.test",
        "client-a.example.test",
        "client-b.example.test",
    ];
    let [ap_mac, radio_mac, client_a_mac, client_b_mac, wrong_mac] = [
        "02:00:00:00:99:10",
        "02:00:00:00:99:11",
        "02:00:00:00:99:21",
        "02:00:00:00:99:22",
        "02:00:00:00:99:99",
    ];
    let build = |edges: Vec<NeighbourhoodEdge>, inventory: Vec<Binding>| {
        let view = TopologyView::new(
            [sw, ap, client_a, client_b]
                .map(|id| canonical_device(id, id))
                .into(),
            edges,
        );
        let mut builder = Builder::new("synthetic-layout".into(), 16).unwrap();
        builder.add_bindings(inventory).unwrap();
        let published = builder
            .reconcile(SourceGraph::from_view(view).unwrap())
            .unwrap();
        let cold = imported(&published).finish().unwrap();
        assert_eq!(cold.relations, published.world.relations);
        assert_eq!(cold.interface_degrees, published.world.interface_degrees);
        cold
    };
    let ap_inventory = || {
        vec![
            Binding::Physical(
                sw.into(),
                12,
                "Port 12".into(),
                Some("02:00:00:00:99:01".into()),
            ),
            Binding::Physical(ap.into(), 2, "eth0".into(), Some(ap_mac.into())),
            Binding::Physical(ap.into(), 5, "ath0".into(), Some(radio_mac.into())),
        ]
    };

    // Direct physical cable missing switch label + peer MAC + switch forwarding report
    // sharing the switch port with wireless clients binds ONLY ap:eth0, never sw:12.
    for reversed in [false, true] {
        let ends = if reversed {
            ((ap, 0, ap_mac), (sw, 0, ""))
        } else {
            ((sw, 0, ""), (ap, 0, ap_mac))
        };
        let cold = build(
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    ends.0,
                    ends.1,
                    "direct-physical",
                    false,
                ),
                learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
                learned_edge("ATTACHED_TO", "fdb-c1", sw, 12, client_a, client_a_mac),
                learned_edge("ATTACHED_TO", "fdb-c2", sw, 12, client_b, client_b_mac),
            ],
            ap_inventory(),
        );
        let cable = cold
            .relations
            .iter()
            .find(|r| r.relation_id == "ap-cable")
            .unwrap();
        assert!(cable.telemetry_eligible, "reversed={reversed}");
        if reversed {
            assert_eq!(
                (cable.source_if_index, cable.target_if_index),
                (Some(2), None)
            );
            assert_eq!(cable.source_if_name.as_deref(), Some("eth0"));
        } else {
            assert_eq!(
                (cable.source_if_index, cable.target_if_index),
                (None, Some(2))
            );
            assert_eq!(cable.target_if_name.as_deref(), Some("eth0"));
        }
        // Learned edges remain ineligible.
        for row in cold
            .relations
            .iter()
            .filter(|r| r.relation_id != "ap-cable")
        {
            assert!(!row.telemetry_eligible, "{}", row.relation_id);
        }
    }

    // Learned-only without direct physical cable must never animate.
    let learned_only = build(
        vec![learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac)],
        ap_inventory(),
    );
    assert!(learned_only.relations.iter().all(|r| !r.telemetry_eligible));

    // Shared MAC across two physical ports on peer (e.g. switch chassis MAC) is withheld.
    let mut shared_mac_inv = ap_inventory();
    shared_mac_inv.push(Binding::Physical(
        ap.into(),
        3,
        "eth1".into(),
        Some(ap_mac.into()),
    ));
    let shared_mac = build(
        vec![
            view_edge(
                "CANONICAL_TOPOLOGY",
                "ap-cable",
                (sw, 0, ""),
                (ap, 0, ap_mac),
                "direct-physical",
                false,
            ),
            learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
        ],
        shared_mac_inv,
    );
    assert!(shared_mac.relations.iter().all(|r| !r.telemetry_eligible));

    // Conflicting switch forwarding MAC, multiple switch ports, stale cables,
    // competing cables, second cabled neighbors on the switch port, or conflicting
    // peer reciprocal reports are all withheld.
    let mut multi_peer_inv = ap_inventory();
    multi_peer_inv.push(Binding::Physical(
        client_a.into(),
        2,
        "eth0".into(),
        Some(client_a_mac.into()),
    ));
    for (bad_edges, inv) in [
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                ),
                learned_edge("ATTACHED_TO", "fdb-wrong", sw, 12, ap, wrong_mac),
            ],
            ap_inventory(),
        ),
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                ),
                learned_edge("ATTACHED_TO", "fdb-12", sw, 12, ap, ap_mac),
                learned_edge("ATTACHED_TO", "fdb-13", sw, 13, ap, ap_mac),
            ],
            ap_inventory(),
        ),
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                )
                .with_stale(true),
                learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
            ],
            ap_inventory(),
        ),
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable-1",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                ),
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable-2",
                    (sw, 0, ""),
                    (ap, 0, radio_mac),
                    "direct-physical",
                    false,
                ),
                learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
            ],
            ap_inventory(),
        ),
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                ),
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "competing-peer-cable",
                    (client_a, 4, "p4"),
                    (ap, 2, "eth0"),
                    "direct-physical",
                    true,
                ),
                learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
            ],
            ap_inventory(),
        ),
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                ),
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "c1-cable",
                    (sw, 0, ""),
                    (client_a, 0, client_a_mac),
                    "direct-physical",
                    false,
                ),
                learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
                learned_edge("ATTACHED_TO", "fdb-c1", sw, 12, client_a, client_a_mac),
            ],
            multi_peer_inv,
        ),
        (
            vec![
                view_edge(
                    "CANONICAL_TOPOLOGY",
                    "ap-cable",
                    (sw, 0, ""),
                    (ap, 0, ap_mac),
                    "direct-physical",
                    false,
                ),
                learned_edge("ATTACHED_TO", "fdb-ap", sw, 12, ap, ap_mac),
                learned_edge("ATTACHED_TO", "fdb-peer-conflict", ap, 2, sw, wrong_mac),
            ],
            ap_inventory(),
        ),
    ] {
        let rejected = build(bad_edges, inv);
        assert!(rejected.relations.iter().all(|r| !r.telemetry_eligible));
    }
}
