## 1. BMP peer session state
- [ ] 1.1 bmp-collector: run `process_bmp_message` with a `MemoryStore`; publish Peer Up/Down on `arancini.peers.<router_ip>.<peer_asn>` (router addr, peer type, peer distinguisher, peer addr, peer BGP id, peer ASN, local ASN, state, reason, timestamp) and router connection state on `arancini.routers.<router_ip>` (connected on Initiation, periodic liveness, disconnected on Termination or loss); Rust tests over hand-built BMP frames
- [ ] 1.2 EventWriter AnalyticsSignals: consume `arancini.peers.>`, write `peer_up`/`peer_down` rows to `bmp_routing_events`, promote to OCSF
- [ ] 1.3 CNPG `bmp_peer_sessions` current-state table and projector keyed by (router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn); idempotent on replayed Peer Up; confidence `unknown` on router disconnect or lapsed liveness, `live` again on replay; retirement after 7 days down/unknown or router device deletion
- [ ] 1.4 Join router address to device and peer address to egress interface subnet on that device; record ambiguity instead of guessing

## 2. Egress set and stitch precedence
- [ ] 2.1 Per-row egress-set eligibility against CNPG interface addresses and BMP-derived upstream ASNs (no dependency on prior projection or shard order), with a bounded cache invalidated on interface/session change
- [ ] 2.2 Horizon projector writes only egress-set entities; acknowledges the rest without a graph call; creates the `asn:<n>` anchor on demand when a stitch is written
- [ ] 2.3 EgressStitch precedence manual > bmp > prefix_origin; one edge per (interface, upstream ASN) aggregating its sessions; BMP-identified edges kept while sessions are down and removed when the last session record is retired; `topo.egress_source` recorded
- [ ] 2.4 Horizon status patches apply to projected upstream ASNs and egress prefixes

## 3. Edge health and Atlas
- [ ] 3.1 Single Elixir health function (aggregated live BMP sessions x Horizon status) with table-driven tests from the design table
- [ ] 3.2 Atlas NIF and God View overlay render router -> interface -> upstream ASN with health and health source; drop transit/IXP/facility/anycast/SaaS rendering paths
- [ ] 3.3 Remove reads of node kinds that are no longer projected from `query_egress_topology`

## 4. Online prune
- [ ] 4.1 Recurring, throttled sweep over out-of-set `ext.*` nodes (including `prefix.*`) and external `topo.*` edges (including interface attachments); conditional delete re-checking membership; starts only when all core replicas run the new version; stored watermark per pass; health event for progress; no startup block
- [ ] 4.2 Live Dgraph test: mixed in-set/out-of-set fixture, entity becoming eligible mid-pass, interrupted and resumed pass, an out-of-set entity recreated after a pass and removed by the next, ingestion running concurrently

## 5. MCP via Horizon (after the serviceradar-commercial endpoints are deployed)
- [ ] 5.1 HorizonProxy allowlist entries for the egress status, shared-fate and customer-cone endpoints, requiring `observability.events.view`
- [ ] 5.2 `topology_blast_radius` modes `shared_fate_spofs` and `customer_cone` call the configured Horizon with the deployment's upstream ASNs and egress prefixes (no customer target) and the existing `seed`, `max_hops`, `limit`, `min_targets` inputs and bounds; map results to internal devices through egress edges; return `horizon_not_configured` / `horizon_endpoint_unavailable` instead of empty results
- [ ] 5.3 Projector fetches current status from the Horizon egress status endpoint for entities that become eligible between snapshots
- [ ] 5.4 Delete `external_spof.rs`, `query_customer_cone` and their NIF wrappers, only after 5.2 is deployed

## 6. Docs
- [ ] 6.1 `docs/docs/network-topology.md`: egress edge model, health sources and their absence, Horizon-dependent MCP modes
- [ ] 6.2 BMP docs: peer session state, connection-based confidence, retirement, and the interface subnet join rule
