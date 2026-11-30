## 1. BMP session state, stitch precedence, health and Atlas (on the current projection)
- [ ] 1.1 bmp-collector: run `process_bmp_message` with a `MemoryStore`; publish Peer Up/Down on `arancini.peers.<router_ip>.<peer_asn>` (router addr, peer type, peer distinguisher, peer addr, peer BGP id, peer ASN, local ASN, state, reason, timestamp) and router connection state on `arancini.routers.<router_ip>` (connected on Initiation, periodic liveness, disconnected on Termination or loss); add both subject families to the `ARANCINI_CAUSAL` stream subjects; Rust tests over hand-built BMP frames
- [ ] 1.2 Collector publish permissions: add exactly `arancini.peers.>` and `arancini.routers.>` to the bmp-collector static user in `_nats_static_users.tpl` and to the edge grant in `managed_component_nats_permissions.ex`
- [ ] 1.3 EventWriter: consume `arancini.peers.>` and `arancini.routers.>` (config and pipeline subject routing); write `peer_up`/`peer_down` rows to `bmp_routing_events` and promote to OCSF; feed router messages to session confidence
- [ ] 1.4 CNPG `bmp_peer_sessions` current-state table and projector keyed by (router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn); idempotent on replayed Peer Up; confidence `unknown` on router disconnect or lapsed liveness, `live` again only on replayed Peer Up or a new transition (a `connected` message alone restores nothing); retirement after 7 days down/unknown or router device deletion
- [ ] 1.5 Join router address to device and peer address to egress interface subnet on that device; record ambiguity instead of guessing
- [ ] 1.6 EgressStitch precedence manual > bmp > prefix_origin selects the primary upstream (`topo.egress_primary`); BMP sessions to other ASNs kept as secondary `bmp` edges; prefix-origin edge only when neither manual nor BMP applies; one edge per (interface, upstream ASN) aggregating its sessions; BMP edges kept while sessions are down and removed when the last session record is retired; `topo.egress_source` recorded
- [ ] 1.7 Single Elixir health function (aggregated live BMP sessions: none/up/partial/down, x Horizon status) with table-driven tests from the design table, including an edge with no live session
- [ ] 1.8 Atlas NIF and God View overlay render router -> interface -> upstream ASN with health and health source

## 2. MCP via Horizon (after the serviceradar-commercial endpoints are deployed)
- [ ] 2.1 HorizonProxy allowlist entries for the egress status, shared-fate and customer-cone endpoints, requiring `observability.events.view`; for these endpoints HorizonProxy builds the ASN/prefix/address scope server-side from the deployment's egress data, rejects caller-supplied scope or customer-target fields and any non-empty URL query string, and validates `seed`, `max_hops` (sent as `max_depth` <= 8), `limit` and `min_targets`, for MCP and HTTP proxy callers alike
- [ ] 2.2 `topology_blast_radius` modes `shared_fate_spofs` and `customer_cone` call the configured Horizon through that boundary with the existing inputs and bounds; map results to internal devices through egress edges; return `horizon_not_configured` / `horizon_endpoint_unavailable` instead of empty results

## 3. Egress-only projection and online prune (only after 2.2 is deployed)
- [ ] 3.1 Egress set from CNPG (interface addresses, operator and BMP upstream ASNs, primary and secondary) plus the Horizon egress status lookup by egress address (most specific covering prefix, its origin ASNs, prefix status, ASN attributes, or `not_covered`); lookup on address/upstream change and once per snapshot generation; keep the last successful result on failure
- [ ] 3.2 Horizon projector writes newly eligible entities from the lookup result, refreshes in-set entities from snapshot rows, acknowledges the rest without a graph call, and creates the `asn:<n>` anchor on demand when a stitch is written; tests for both shard orders and for an address added between snapshots
- [ ] 3.3 Horizon status patches apply to projected upstream ASNs and egress prefixes
- [ ] 3.4 Remove reads of node kinds that are no longer projected from `query_egress_topology`; drop transit/IXP/facility/anycast/SaaS rendering paths from Atlas
- [ ] 3.5 Recurring, throttled sweep over out-of-set `ext.*` nodes (including `prefix.*`) and external `topo.*` edges (including interface attachments); conditional delete re-checking membership; defer deletes that depend on an egress lookup not yet resolved for the current egress inputs (never delete on a stale result); starts only when all core replicas run the new version; stored watermark per pass; pass summary log line; no startup block
- [ ] 3.6 Live Dgraph test: mixed in-set/out-of-set fixture, entity becoming eligible mid-pass, interrupted and resumed pass, lookup failing after an egress address change (no delete), an out-of-set entity recreated after a pass and removed by the next, ingestion running concurrently

## 4. Remove the Dgraph analyses
- [ ] 4.1 Delete `external_spof.rs`, `query_customer_cone` and their NIF wrappers

## 5. Docs
- [ ] 5.1 `docs/docs/network-topology.md`: egress edge model (primary and secondary upstreams), health sources and their absence, Horizon-dependent MCP modes
- [ ] 5.2 BMP docs: peer session state, connection-based confidence, retirement, and the interface subnet join rule
