## 1. BMP peer session state
- [ ] 1.1 bmp-collector: run `process_bmp_message` with a `MemoryStore`; publish Peer Up/Down on `arancini.peers.<router_ip>.<peer_asn>` (router addr, peer addr, peer BGP id, peer ASN, local ASN, state, reason, timestamp) and Initiation `sysName`; Rust tests over hand-built BMP frames
- [ ] 1.2 EventWriter AnalyticsSignals: consume `arancini.peers.>`, write `peer_up`/`peer_down` rows to `bmp_routing_events`, promote to OCSF
- [ ] 1.3 CNPG `bmp_peer_sessions` current-state table and projector keyed by (router_ip, peer_ip, peer_asn); idempotent on replayed Peer Up; `unknown` after the staleness horizon
- [ ] 1.4 Join router address to device and peer address to egress interface subnet on that device; record ambiguity instead of guessing

## 2. Egress set and stitch precedence
- [ ] 2.1 Egress set computation (upstream ASNs from operator setting, BMP sessions and covering-prefix origin; egress prefixes) with a bounded cache and invalidation on interface/session change
- [ ] 2.2 Horizon projector writes only egress-set entities; acknowledges the rest without a graph call
- [ ] 2.3 EgressStitch precedence manual > bmp > prefix_origin, one edge per distinct BMP peer ASN, `topo.egress_source` recorded
- [ ] 2.4 Horizon status patches apply to projected upstream ASNs and egress prefixes

## 3. Edge health and Atlas
- [ ] 3.1 Single Elixir health function (BMP session x Horizon status) with table-driven tests from the design table
- [ ] 3.2 Atlas NIF and God View overlay render router -> interface -> upstream ASN with health, health source and Horizon deep link; drop transit/IXP/facility/anycast/SaaS rendering paths
- [ ] 3.3 Remove reads of node kinds that are no longer projected from `query_egress_topology`

## 4. MCP via Horizon
- [ ] 4.1 HorizonProxy allowlist entries for the shared-fate, customer-cone and status endpoints (after the serviceradar-commercial endpoints exist)
- [ ] 4.2 `topology_blast_radius` modes `shared_fate_spofs` and `customer_cone` call Horizon with the deployment's upstream ASNs and egress prefixes; map results to internal devices through egress edges; return `horizon_not_configured` / `horizon_endpoint_unavailable` instead of empty results
- [ ] 4.3 Delete `external_spof.rs`, `query_customer_cone` and their NIF wrappers

## 5. Online prune
- [ ] 5.1 Throttled, resumable background job deleting out-of-set `ext.*` nodes and external `topo.*` edges with a stored watermark; health event for progress; no startup block
- [ ] 5.2 Live Dgraph test: mixed in-set/out-of-set fixture, interrupted and resumed prune, ingestion running concurrently

## 6. Docs
- [ ] 6.1 `docs/docs/network-topology.md`: egress edge model, health sources and their absence, Horizon-dependent MCP modes
- [ ] 6.2 BMP docs: peer session state and the interface subnet join rule
