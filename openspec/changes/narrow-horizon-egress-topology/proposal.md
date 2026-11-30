# Change: Narrow the Horizon graph projection to the egress edge

## Why

ServiceRadar Atlas uses Horizon for one thing: showing how each egress router
connects to the Internet, and whether that connection is healthy. To serve that,
the Horizon topology projector writes Horizon's whole external graph into Dgraph:
Horizon probe sites (`Vantage`), every traceroute hop (`TransitRouter`), IXPs,
facilities, anycast PoPs, SaaS targets, prefixes, and an ASN graph expanded from
CAIDA AS relationships. The graph grows with the Internet, while Atlas draws only
the few entities on this deployment's egress edge.

Keeping that mirror current was the source of the Dgraph write storm fixed in
#7164. Every snapshot refreshed the lease of every mirrored entity, so each
refresh rewrote large parts of the graph and piled up MVCC history far larger
than the live data. The mirror also does not answer the question Atlas asks: no BGP session
state exists anywhere in the graph. It holds only Horizon's `outage_state`,
`rpki_state` and `rtbh_active` flags.

Two consumers use the wider graph: the MCP `topology_blast_radius` modes
`shared_fate_spofs` and `customer_cone`. Those analyses are about the Internet
graph, which Horizon owns, so Horizon should compute them.

## What Changes

- **Egress-only projection.** The Horizon projector SHALL write to Dgraph only
  the external entities that sit on an egress edge of this deployment:
  - the upstream ASN of each egress interface;
  - the prefixes that cover this deployment's egress addresses;
  - the status of both (outage, RTBH, RPKI).

  The covering prefixes and their origin ASNs are discovered with Horizon's egress
  status lookup by egress address, which also returns their current status and
  attributes. Membership therefore depends neither on the order in which snapshot
  shards arrive nor on rows an earlier snapshot projected. Snapshot rows only
  refresh entities already in the set; everything else in a Horizon snapshot is
  acknowledged without a graph write.
- **Upstream ASN derivation without Horizon probe paths.** The primary upstream
  of each egress interface is chosen by, in order:
  1. the operator setting `egress_upstream_asn`;
  2. the peer ASN of an eBGP session that BMP has reported on that interface;
  3. the origin ASN of the most specific Horizon prefix that covers the interface's
     global address, as today.

  BMP-observed sessions to other ASNs remain as separate secondary edges marked
  `bmp`. A BMP edge is kept while its sessions are down, so a failed upstream shows
  as down instead of disappearing. Today, automatic stitching works only when one
  of Horizon's probe paths happened to cross a covering prefix.
- **BGP session health from BMP (new).** `bmp-collector` SHALL publish BMP Peer
  Up and Peer Down on `arancini.peers.>`, and the state of each router's BMP
  connection on `arancini.routers.>`, both tagged with a collector-generated
  connection id. Events from an earlier connection are discarded. Today it decodes Peer Up/Down and drops
  them, because it runs without a state store. Both subject families are bound to
  the collector's JetStream stream, the collector's publish permissions are
  widened by exactly those two families, and EventWriter consumes both.
  EventWriter SHALL keep a current-state projection per session, keyed by router
  address, BMP peer type, peer distinguisher, peer address and peer ASN.
  Confidence in a session's state follows the router's BMP connection: when the
  connection is lost or replaced by a new connection, that router's sessions
  become `unknown` until the router reports them again. The projection is
  joined to the ServiceRadar device that owns the router address, and to the
  egress interface whose subnet contains the peer address. A committed session
  change that adds or retires a BMP edge triggers the existing egress stitch
  reconciliation for that device.
- **Atlas egress health.** The Atlas Internet egress layer SHALL show each egress
  edge as router, then interface, then upstream ASN, with one edge per interface
  and upstream ASN. The edge's health combines the state of its BGP sessions from
  BMP with Horizon status for the upstream ASN and our own prefixes, and is
  reported as healthy, degraded, down or unknown.
- **MCP shared fate and customer cone served by Horizon.** Once the Horizon
  endpoints are deployed, these modes SHALL call them through `HorizonProxy` with
  the existing MCP inputs (`seed`, `max_hops`, `limit`, `min_targets`) and their
  current bounds and normalization (out-of-range values clamped, invalid values
  defaulted). For the egress status, shared-fate and customer-cone endpoints,
  `HorizonProxy` itself builds the ASN, prefix and address scope from this
  deployment's egress data, rejects caller-supplied scope or customer-target
  fields and any non-empty URL query string, and validates the permitted inputs, for MCP and HTTP proxy callers
  alike. When Horizon is not configured, the modes SHALL return
  `horizon_not_configured`, and with a configured Horizon older than the
  documented minimum version, `horizon_endpoint_unavailable`, never an empty
  result. The Dgraph implementations (`external_spof.rs`,
  `query_customer_cone`) stay in place until the switch, and are removed only
  after it. **BREAKING** for MCP clients that relied on these modes without
  Horizon configured.
- **Prune the existing mirror online.** A throttled, recurring background sweep
  SHALL delete external nodes, prefix records and edges that the narrowed
  projection no longer owns. Each delete re-checks membership, the sweep starts
  only when every core replica runs the new version, and ingestion and reads stay
  up throughout. A delete that depends on an egress lookup not yet resolved for
  the current egress inputs is deferred. The egress-only filter and the sweep are enabled only
  when every serving core and web-ng replica reports a version with the Horizon-backed MCP modes, so no replica still serving the Dgraph analyses loses its inputs.

## Impact

- Affected specs:
  - `horizon-egress-topology` (new);
  - `observability-signals` (ADDED: BMP peer session state);
  - `mcp` (ADDED: Horizon-served blast-radius modes);
  - `topology-god-view` (ADDED: egress edge health).
- Affected code:
  - `rust/bmp-collector` (Peer Up/Down and connection-state publish, stream subjects);
  - collector publish permissions in `helm/serviceradar/templates/_nats_static_users.tpl` and `edge/managed_component_nats_permissions.ex`;
  - EventWriter `config.ex`, `pipeline.ex`, `analytics_signals.ex` and a new BMP session projection;
  - `horizon_topology.ex`, `external_projection.ex`, `egress_stitch.ex`;
  - in `rust/dgraph-topology`: `external_writes.rs`, `external_reads.rs`, `external_spof.rs` (removed after the switch), `types/external.rs`;
  - `topology_atlas_nif`;
  - the web-ng God View Horizon egress overlay and its JS renderers;
  - `mcp/tools.ex`, `api/access.ex` and `horizon_proxy.ex` (allowlist).
- Cross-repo dependency and ordering: the Horizon endpoints for egress status,
  shared fate and customer cone are specified and built first, in
  `carverauto/serviceradar-commercial` (`add-horizon-egress-scoped-analyses`).
  Rollout order: (1) BMP session state, the health function and Atlas health on
  the current projection; (2) after those endpoints are deployed, the MCP switch
  to Horizon; (3) only then the egress-only projection filter and the prune sweep;
  (4) removal of the Dgraph SPOF and cone code. Until step 2 the MCP modes keep
  working on their current Dgraph implementation over the full projection.
- Ships in the same release as, or after, #7164's write-storm fix.
