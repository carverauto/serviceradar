# Change: Narrow the Horizon graph projection to the egress edge

## Why

ServiceRadar Atlas uses Horizon for one thing: showing how each egress router
connects to the Internet, and whether that connection is healthy. To serve that,
the Horizon topology projector writes Horizon's whole external graph into Dgraph:
Horizon probe sites (`Vantage`), every traceroute hop (`TransitRouter`), IXPs,
facilities, anycast PoPs, SaaS targets, prefixes, and an ASN graph expanded from
CAIDA AS relationships. A demo deployment holds thousands of ASN and transit-router
nodes and tens of thousands of links, while Atlas draws a few dozen of them.

Keeping that mirror current was the source of the Dgraph write storm fixed in
#7164. The writes left the graph at roughly 200 GiB of MVCC history around tens of
megabytes of live data. Replicas took hours to resync, and Alphas were repeatedly
OOM-killed. The mirror also does not answer the question Atlas asks: no BGP session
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

  Eligibility is decided per snapshot row against current interface data, so the
  order in which snapshot shards arrive does not matter. Everything else in a
  Horizon snapshot is acknowledged without a graph write.
- **Upstream ASN derivation without Horizon probe paths.** Each egress interface
  is stitched to its upstream ASN by, in order:
  1. the operator setting `egress_upstream_asn`;
  2. the peer ASN of an eBGP session that BMP has reported on that interface. The
     edge is kept while the session is down, so a failed upstream shows as down
     instead of disappearing;
  3. the origin ASN of the most specific Horizon prefix that covers the interface's
     global address, as today.

  Today, automatic stitching works only when one of Horizon's probe paths happened
  to cross a covering prefix.
- **BGP session health from BMP (new).** `bmp-collector` SHALL publish BMP Peer
  Up and Peer Down, and the state of each router's BMP connection. Today it decodes
  Peer Up/Down and drops them, because it runs without a state store. EventWriter
  SHALL keep a current-state projection per session, keyed by router address, BMP
  peer type, peer distinguisher, peer address and peer ASN. Confidence in a
  session's state follows the router's BMP connection: when the connection is
  lost, that router's sessions become `unknown`. The projection is joined to the
  ServiceRadar device that owns the router address, and to the egress interface
  whose subnet contains the peer address.
- **Atlas egress health.** The Atlas Internet egress layer SHALL show each egress
  edge as router, then interface, then upstream ASN, with one edge per interface
  and upstream ASN. The edge's health combines the state of its BGP sessions from
  BMP with Horizon status for the upstream ASN and our own prefixes, and is
  reported as healthy, degraded, down or unknown.
- **MCP shared fate and customer cone served by Horizon.** Once the Horizon
  endpoints are deployed, these modes SHALL call them through `HorizonProxy`,
  passing this deployment's upstream ASNs and egress prefixes and the existing MCP
  inputs (`seed`, `max_hops`, `limit`, `min_targets`) with their current bounds.
  When Horizon is not configured, they SHALL return `horizon_not_configured`. The
  Dgraph implementations (`external_spof.rs`, `query_customer_cone`) stay in place
  until the switch, and are removed only after it. **BREAKING** for MCP clients
  that relied on these modes without Horizon configured.
- **Prune the existing mirror online.** A throttled, recurring background sweep
  SHALL delete external nodes, prefix records and edges that the narrowed
  projection no longer owns. Each delete re-checks membership, the sweep starts
  only when every core replica runs the new version, and ingestion and reads stay
  up throughout.

## Impact

- Affected specs:
  - `horizon-egress-topology` (new);
  - `observability-signals` (ADDED: BMP peer session state);
  - `mcp` (ADDED: Horizon-served blast-radius modes);
  - `topology-god-view` (ADDED: egress edge health).
- Affected code:
  - `rust/bmp-collector` (Peer Up/Down and connection-state publish);
  - EventWriter `analytics_signals.ex` and a new BMP session projection;
  - `horizon_topology.ex`, `external_projection.ex`, `egress_stitch.ex`;
  - in `rust/dgraph-topology`: `external_writes.rs`, `external_reads.rs`, `external_spof.rs` (removed after the switch), `types/external.rs`;
  - `topology_atlas_nif`;
  - the web-ng God View Horizon egress overlay and its JS renderers;
  - `mcp/tools.ex`, `api/access.ex` and `horizon_proxy.ex` (allowlist).
- Cross-repo dependency and ordering: the Horizon endpoints for egress status,
  shared fate and customer cone are specified and built first, in
  `carverauto/serviceradar-commercial` (`add-horizon-egress-scoped-analyses`).
  The MCP switch, the removal of the Dgraph SPOF and cone code, and the status
  lookup for newly eligible entities land only after those endpoints are deployed.
  Until then the MCP modes keep working on their current Dgraph implementation.
- Ships in the same release as, or after, #7164's write-storm fix.
