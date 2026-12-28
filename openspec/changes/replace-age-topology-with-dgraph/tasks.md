## 1. Shared client and migrator

- [x] 1.1 Pin `dgraph-client` from `marvin-hansen/dgraph-rs` in the root
      `Cargo.toml` `[workspace.dependencies]` (crates.io version if published,
      otherwise a git `crate.spec` with the scrith `protoc` annotation). Do not
      recreate `rust/dgraph-client`.
- [x] 1.2 Extract the generic schema runner from scrith (`verify` / `apply` /
      scoped `remove` / `connect` / env resolution / `Outcome`) into
      `dgraph-migrate`. Schema string and predicate/type lists are parameters.
      Never `drop_all`.
- [x] 1.3 Consume `dgraph-migrate` from ServiceRadar and leave scrith's SMDB
      schema in scrith. Document the split in `rust/README_RUST.md`.
- [x] 1.4 Run `bazel run //third_party/crate_mirror:sync` if the pin is a
      crates.io version. Verify `cargo check -p dgraph-topology` standalone
      **and** `bazel build` of the new targets. Git pin: crate_mirror skipped.

## 2. Topology schema and Rust library

- [x] 2.1 Add `rust/dgraph-topology` (crate `dgraph_topology`): DQL schema with
      namespaced predicates (`device.*`, `iface.*`, `hop.*`, `collector.*`,
      `topo.*`, `prefix.*`, `change.*`), types `Device`, `Interface`,
      `HopNode`, `Collector`, `Service`, `TopologyEdge`, `Prefix`, `Change`.
      `device.id`, `topo.link_key`, `prefix.cidr`, and `change.id` carry
      `@upsert`.
- [x] 2.2 Reify property-rich edges as `TopologyEdge` nodes (`topo.src` /
      `topo.dst` `[uid] @reverse`, `topo.kind`, directional telemetry,
      confidence, `capacity_bps`, `telemetry_eligible`). Plain
      `device.interfaces` MAY stay a `[uid] @reverse` until it grows
      properties.
- [x] 2.3 Implement typed JSON mutations (not RDF): upsert device, interface,
      prefix, change, canonical edge, mapper evidence edge, config-declared
      edge, MTR path; prune stale; rebuild canonical. Treat a skipped `@if`
      as failure by reading named query blocks.
- [x] 2.4 Implement typed reads that return the canonical directional edge
      shape God View already consumes (`source`, `target`, `if_index_ab` /
      `if_index_ba`, directional flow, `capacity_bps`, `telemetry_eligible`,
      evidence metadata).
- [x] 2.5 Schema tests: apply is idempotent; verify reports missing
      predicates; remove drops only named predicates; a second apply after
      remove restores the schema. Fixture is `DgraphInstance::acquire()`
      (local Docker on Linux) or `DGRAPH_TEST_STRATEGY=existing` (`dgraph-ci`).
      The product instance lives in the `demo` namespace.

## 3. Elixir NIF

- [x] 3.1 Add `elixir/serviceradar_core/native/dgraph_nif` wrapping
      `dgraph_topology`. Typed `NifMap` / `NifTaggedEnum` ABI, not JSON.
      Dedicated `tokio` runtime; NIFs scheduled `DirtyIo`; `catch_unwind` per
      call.
- [x] 3.2 Add `ServiceRadar.Dgraph` as the Elixir facade. Writes go through
      typed functions. Read-only DQL escape hatch refuses mutations.
- [x] 3.3 Connection string, ACL, namespace, and TLS mode come from runtime
      config / env (`dgraph://...`), not from `network_credential_secrets`.
- [x] 3.4 Unit tests for the ABI (ok/error atoms, mutation refusal, panic
      isolation) without a live cluster; integration tests tagged and pointed
      at `dgraph-ci` or `DgraphInstance::acquire()`.

## 4. Cluster wiring

- [x] 4.1 Docker Compose: Dgraph service (ACL on, TLS off, `sslmode=disable`),
      generated ACL secret on first boot, schema one-shot using the Bazel
      migrator image. `docker compose up -d` reaches healthy without manual
      Dgraph steps.
- [x] 4.2 Helm: embed Dgraph in `helm/serviceradar` (official chart
      dependency or in-tree templates), enabled by default. Pin Harbor
      `v25.4.0` (or the current mirrored tag). Generate ACL Secret;
      wire TLS; wait Ready; run schema Job. `single` and `ha` value
      profiles from `k8s/dgraph`. No new `scripts/` installer.
- [x] 4.3 `dgraph.enabled=false` plus external endpoint for CI
      (`dgraph-ci`) and one-time cutover from the standalone demo
      cluster. Documented install path is the embedded chart.
- [x] 4.4 CI crate tests may use `dgraph-ci` with
      `DGRAPH_TEST_STRATEGY=existing` or `DgraphInstance::acquire()`
      locally. Product-install tests template the embedded chart.

## 5. Dual-write adapters

- [x] 5.1 Add `GRAPH_BACKEND=age|dual|dgraph` and `GRAPH_READ=age|dgraph`
      (Helm values + env). Default during rollout: backend `dual`, read `age`.
- [x] 5.2 Point `TopologyGraph` writers (links, interfaces, canonical rebuild,
      pruning, risk-summary scalars, MTR paths) at `ServiceRadar.Dgraph` when
      backend is `dual` or `dgraph`. Keep AGE writes when backend is `age` or
      `dual`.
- [x] 5.3 Stop interpolating Cypher for Dgraph writes. AGE Cypher stays inside
      `ServiceRadar.Graph` until AGE writes stop.
- [x] 5.4 Arbitration, confidence gating, and stale-TTL stay in the existing
      modules; only the persist/query adapter changes. Idempotent upsert on
      `topo.link_key`.

## 6. Readers

- [x] 6.1 God View snapshot fetch uses Dgraph when `GRAPH_READ=dgraph`, AGE
      otherwise. Snapshot Arrow contract is unchanged.
- [x] 6.2 SRQL: add `in:graph` / `in:graph_dql` executing read-only DQL and
      returning the same `{nodes, edges}` wrapper as `graph_cypher`. Refuse
      mutations.
- [x] 6.3 Keep `in:graph_cypher` working against AGE until AGE is retired.
- [x] 6.4 Causal hydrator `TOPOLOGY_EDGES_QUERY` switches to `in:graph` when
      `GRAPH_READ=dgraph`.

## 7. AGE-to-Dgraph migrator

- [x] 7.1 Add `rust/age-to-dgraph` Bazel `rust_binary` with modes `rebuild`
      (default: canonical rebuild from evidence into Dgraph) and `checksum`
      (compare AGE vs Dgraph counts + canonical-edge content hash).
- [x] 7.2 Optional dump-and-load path for lab graphs with no evidence tables.
      Fixtures are synthetic. Live dumps never enter the repository.
- [x] 7.3 Helm Job / compose one-shot invoke the binary. Checksum failure
      fails the Job and MUST NOT flip `GRAPH_READ`.
- [x] 7.4 Operator-safe reset: documented rebuild-from-evidence against
      Dgraph, with pre/post counts, matching the existing AGE reset contract.

## 8. Cutover and tests

- [x] 8.1 Integration: dual-write a synthetic topology, checksum passes,
      `GRAPH_READ=dgraph` serves God View and SRQL, flipping back to AGE still
      serves the shadow graph.
- [x] 8.2 Idempotence: re-running rebuild and schema migrate is a no-op on a
      current cluster.
- [x] 8.3 Stale-edge TTL and MTR path prune behave the same on Dgraph as on
      AGE for the synthetic fixture.
- [x] 8.4 Demo cutover: checksum Job green, `GRAPH_READ=dgraph`, then
      `GRAPH_BACKEND=dgraph`. Record rollback as `GRAPH_READ=age`.
      Checksum green (13 edges, matching hash). Demo overlay is
      `graph.backend=dgraph` / `graph.read=dgraph`. Rollback: `graph.read=age`
      (restore `graph.backend=dual` if AGE must be refreshed).
- [x] 8.5 Do not remove AGE from the CNPG image in this change.

## 9. Coordination

- [x] 9.1 Note on in-flight AGE writers (`add-endpoint-sbom-inventory`,
      `fix-topology-evidence-pipeline-resilience`, and any remaining
      `add-causal-engine` graph projection) that new graph writes target
      Dgraph, not new AGE Cypher. Do not depend on `add-causal-engine`
      shipping inside ServiceRadar.
- [x] 9.2 Mark `add-rust-dgraph-client` as superseded by `dgraph-rs`; do not
      land `rust/dgraph-client` in this repo.

## 10. Network config facts (CNPG)

- [x] 10.1 Ash resource + migration `network_config_revisions` in `platform`:
      device_uid, source, config_kind (`running` | `startup`), retrieved_at,
      content_hash, body, parser_version. `migrate?: false` if the table needs
      a raw SQL migration; attributes must match.
- [x] 10.2 Ash resource + migration `network_config_interface_facts`:
      revision_id, device_uid, if_name, ipv4_prefix, ipv6_prefix, vlan,
      description, shutdown, vrf. Unique on `(revision_id, if_name)`.
- [x] 10.3 Downparser (Rust, Bazel-tested) that reads a revision body and
      writes interface facts. V1 extracts name, prefixes, description, VLAN,
      shutdown from invented IOS-like fixtures. Live dumps never enter git.
- [x] 10.4 Projector: turn interface facts into `TopologyGraph` payloads with
      `ingestor=network_config_v1`, `evidence_class=config-declared`,
      `protocol=config`. Upsert Prefix nodes and `iface.prefixes`. Do not
      overwrite `direct-physical` backbone edges.

## 11. Change impact

- [x] 11.1 Ash resource + migration `network_changes`: external id, source,
      kind (`upgrade` | `config` | `other`), window_start, window_end,
      status, selector (device uids, IPs, CIDRs). Graph projection creates
      the `Change` node and `change.affects` edges to Device / Prefix.
- [x] 11.2 Typed NIF `downstream_of(from_ids, to_ids)` returning the graph
      fact (reachable / disjoint) over canonical topology after Prefix
      expansion. This is a Spaceoid hydrator, not a product verdict.
- [x] 11.3 Synthetic fixture: Change A affects `192.0.2.0/24`, Change B
      affects `198.51.100.0/24`, B's prefix is downstream of `192.0.2.1`.
      `downstream_of` is true. Inverse (disjoint topology, non-overlapping
      windows stored only on the CNPG row) is false. Do not return
      postpone/sequence from ServiceRadar.
- [x] 11.4 Do not materialize `change.blocks` edges in v1.
- [x] 11.5 Freeze the NMS extension snapshot + ChangeImpact contract in
      `specs/scrith-causal-integration` (separate Dgraphs, NMS-neutral
      snapshot, SR as reference plugin). Implement the ServiceRadar
      snapshot surface only. Do not implement scrith core, the extension
      host, or causaloids in this repo.

## 12. OpenText config retrieve

- [x] 12.1 New plugin action on `opentext-nom` (or a sibling package) that
      retrieves running-config for a device and submits it as an artifact.
      Do not parse inside Wasm. Do not fold this into `list device`.
- [x] 12.2 Core ingest path: artifact -> `network_config_revisions` ->
      downparser job. Credentials stay on the unified credential rule;
      nothing new in Helm/env for the NA password.

## 13. Topology provenance

- [ ] 13.1 Define live, snapshot, and scratch Dgraph namespace roles.
      Ash `topology_graph_snapshots` catalog: `as_of`, reason
      (`scheduled`|`change_window`|`manual`|`dry_run`), namespace id,
      fingerprint, retention. ACL required (namespaces do not isolate
      without it).
- [ ] 13.2 Snapshot job: copy or rebuild-from-evidence into a new
      namespace, apply the same topology schema, record the catalog row.
      Do not snapshot on unchanged heartbeats. GC expired namespaces with
      scoped remove, never `drop_all`.
- [ ] 13.3 Dry-run projector writes a proposed graph into a scratch
      namespace only. Live is unchanged. Same canonical-edge DQL works
      against scratch. Optional thin `topology_graph_mutations` index
      (`evidence_refs`) for "which link_keys cite revision R".
- [ ] 13.4 Tests with invented fixtures: live vs snapshot namespaces
      return different neighbourhoods; dry-run scratch differs from live
      on a prefix change; GC of scratch does not touch live; no DQL
      spans two namespaces.

## 14. Remaining AGE retirement

The completed cutover retained AGE for compatibility under task 8.5. Retirement
is tracked here as follow-up work. Disabling or dropping the extension is gated
on migrating active consumers and verifying their replacement behavior; a
Dgraph-only God View reader does not establish that the extension is unused.

- [x] 14.1 Move SRQL `in:device_graph` off
      `public.age_device_neighborhood`, and retire or explicitly migrate the
      `in:graph_cypher` API. Audit saved queries and dashboards before removing
      either public query surface; keep `in:graph` / `in:graph_dql` as the
      Dgraph paths.
      `in:device_graph` reads `TopologyClient::query_device_neighborhood`.
      `in:graph_cypher` is retired: the parser refuses it with an error that
      names `in:graph dql:`. The audit found no shipped saved query, dashboard
      package, seed or SRQL catalog entry using either surface; the only
      in-repo consumer was the correlation hydrator, now Dgraph-only.
      web-ng executes both `in:device_graph` and `in:graph` against Dgraph
      (`ServiceRadarWebNG.SRQL.GraphQuery`) instead of SQL translation, and
      `in:graph` rows come from the crate's shared `wrap_dql_value`. The
      hydrator reads `CONNECTS_TO`, `CANONICAL_TOPOLOGY`, `LOGICAL_PEER` and
      `MANAGED_BY`; `MANAGED_BY` / `MANAGES` are now projected to Dgraph
      (`DgraphPersist.upsert_managed_by`) beside the AGE write that 14.4
      removes. `CONTAINS`, `BACKED_BY` and `DEPENDS_ON` have no writers in
      either backend (GitHub issue #6297).
- [x] 14.2 Move dashboard MTR overlay/count queries in
      `DashboardLive.Data.Mtr` to Dgraph and verify overlays with invented
      MTR paths. Remove the direct `ServiceRadarWebNG.Graph` queries so an
      unavailable AGE graph cannot silently appear as an empty overlay.
      `MTR_PATH` edges now carry `topo.avg_rtt_us`, `topo.loss_pct`,
      `topo.jitter_us`, `topo.from_hop` and `topo.to_hop`, read through the
      typed `query_mtr_paths`. The dashboard, full-screen map and God View show
      an unavailable notice on a failed read. `ServiceRadarWebNG.Graph` is
      deleted and `mix graph.ready` probes Dgraph.
- [x] 14.3 Move canonical-edge telemetry reads and refresh writes in
      `TopologyGraph.Telemetry.Edges` and `TopologyGraph.Telemetry.Refresh`
      to the typed Dgraph path. Verify directional packet flow, capacity,
      stale-edge behavior, and refresh failure handling before retiring their
      AGE queries and relationship-update locking.
      Refresh reads `query_canonical_edges` and writes
      `update_canonical_edge_telemetry` only; stale canonical edges are pruned
      by reconciliation before refresh runs. The AGE batch query, its batch
      size setting and the AGE-only relationship-update locking are gone.
- [x] 14.4 Make application, runtime, Helm, Compose, and correlation-hydrator
      defaults consistent with Dgraph authority. Remove implicit AGE fallback
      for missing or invalid backend flags, and report unresolved Dgraph
      configuration explicitly. Audit remaining graph writers and diagnostic
      tasks, including `graph.ready`, for compatibility-only AGE behavior.
      `GRAPH_BACKEND` / `GRAPH_READ`, `graph.backend` / `graph.read` and the
      AGE graph name setting are removed. `TopologyGraph.Store.writable?/0`
      logs an unresolved Dgraph endpoint once per transition, and the chart
      refuses to render without Dgraph. Every writer (links, interfaces,
      MANAGED_BY, risk scalars, config facts, MTR paths, pruning, canonical
      reconciliation) is Dgraph-only. `ServiceRadar.Graph`,
      `RuntimeTopologyProjection` and the AGE query builders are deleted.
      The AGE-to-Dgraph migrator (binary, Helm Job, Compose one-shot) is
      retired: its checksum compared against AGE, which no longer receives
      writes. AGE-only maintenance (unseen-link prune, legacy attachment
      reconciliation) is dropped. Elixir integration coverage of graph
      contents moves to a Dgraph fixture tracked in #6298.
- [x] 14.5 Audit schema/bootstrap and migration dependencies before disabling
      AGE: CNPG extension creation, `shared_preload_libraries`, startup graph
      ownership/catalog checks, database search paths, neighborhood functions,
      and the retained historical migrations. Define a migrations-only
      retirement path that preserves relational evidence and unrelated data;
      do not rewrite historical migrations or use an unreviewed cascade drop.
      Migration `20261104004947_retire_apache_age_graph_storage` drops
      `public.age_device_neighborhood`, `platform.runtime_topology_links`
      (the projection meta table stays: canonical rebuild uses it), every
      graph registered in `ag_catalog.ag_graph` via `drop_graph(name, true)`,
      and then `DROP EXTENSION age RESTRICT` and the empty `ag_catalog`. The
      cascade is bounded at run time: the migration refuses, naming them, if
      `pg_depend` shows any object outside the graph schemas depending on
      one. Baseline-built databases hold the graph schemas WITHOUT
      `ag_graph` rows (the dump never calls `create_graph`), so schemas made
      only of AGE-typed tables are removed with explicit non-cascading
      `DROP TABLE` / `DROP SEQUENCE` / `DROP SCHEMA`. A role that does not
      own the extension (the CI schema generation, migrated as `srql`)
      removes the graphs and leaves the empty extension with a warning.
      `StartupMigrations` no longer grants on `ag_catalog`, re-owns graph
      schemas or manages `age_device_neighborhood`; `ag_catalog` is gone from
      every default and configured search_path (Elixir configs, environment
      textprotos and their embedded `.binpb`, config fixtures, the Helm
      config and dev scripts), and Helm no longer preloads `age`. Historical
      migrations are unchanged.
- [ ] 14.6 After active consumers are migrated, update the CNPG image and
      extension ABI/build checks, Helm/bootstrap tests, and Compose startup
      configuration to remove the AGE runtime dependency. Verify fresh install
      and upgrade behavior before removing the extension from deployed images.
      Partial: the Helm chart no longer preloads `age`. Still open, blocked on
      carverauto/serviceradar-control#192: regenerating the schema baseline
      without AGE objects, then removing AGE from the CNPG image and its
      ABI/build checks (`docker/images/cnpg_image.bzl`,
      `check_extension_abi.py`), the Compose `shared_preload_libraries` and
      PG16-to-PG18 scripts, the srql-fixtures cluster preload/extension, the
      `//rust/integration-db` extension and graph setup, and the bootstrap
      test's AGE install. Each is still needed while the baseline and the
      historical migrations create AGE objects.
- [ ] 14.7 Run focused replacement-path and retirement integration tests with
      independently invented data, verify the Dgraph scratch namespace and
      database cleanup, and run the complete required repository gate. Record
      which compatibility consumers remain before marking retirement complete.
      Retirement-migration evidence (srql-fixtures scratch databases, all
      dropped): a baseline-built database (staging `mix
      serviceradar.db.migrate`) and a full-replay database seeded with
      invented topology (`platform_graph` labels, property indexes and edges,
      plus the legacy graphs) both end with no `age` extension, no graph or
      `ag_catalog` schema and no AGE-typed column, relational evidence rows
      intact; a second run is a no-op. A probe database showed the guard
      refusing a `platform` view over a label table, and the non-owner
      warning path. `make test` ran green. Dgraph scratch-namespace
      integration coverage (#6298) uses `ServiceRadar.TestSupport.DgraphScratch`
      and `//rust/dgraph-topology:dgraph_scratch_cli` only in Core Integration.
      `MtrGraphIntegrationTest` and `MapperDgraphProjectionTest` allocate a
      namespace per module. In `EndpointAttachmentE2ETest`, only the FDB
      rebuild case requires a Dgraph namespace.
      Left unchecked: the compatibility consumers
      listed under 14.6 remain until carverauto/serviceradar-control#192
      lands.
