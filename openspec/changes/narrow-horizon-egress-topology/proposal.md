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

  Everything else in a Horizon snapshot is acknowledged without a graph write.
- **Upstream ASN derivation without Horizon probe paths.** Each egress interface
  is stitched to its upstream ASN by, in order:
  1. the operator setting `egress_upstream_asn`;
  2. the peer ASN of an established eBGP session on that interface, from BMP;
  3. the origin ASN of the most specific Horizon prefix that covers the interface's
     global address, as today.

  Today, automatic stitching works only when one of Horizon's probe paths happened
  to cross a covering prefix.
- **BGP session health from BMP (new).** `bmp-collector` SHALL publish BMP Peer
  Up and Peer Down. Today it decodes them and drops them, because it runs without
  a state store. EventWriter SHALL keep a current-state projection per session,
  keyed by router address, peer address and peer ASN. The projection is joined to
  the ServiceRadar device that owns the router address, and to the egress
  interface whose subnet contains the peer address.
- **Atlas egress health.** The Atlas Internet egress layer SHALL show each egress
  edge as router, then interface, then upstream ASN. The edge's health combines
  BGP session state from BMP with Horizon status for the upstream ASN and our own
  prefixes, and is reported as healthy, degraded, down or unknown.
- **MCP shared fate and customer cone served by Horizon.** These modes SHALL call
  new Horizon endpoints through `HorizonProxy`, passing this deployment's upstream
  ASNs and egress prefixes. When Horizon is not configured, they SHALL return
  `horizon_not_configured`. The Dgraph implementations (`external_spof.rs`,
  `query_customer_cone`) are removed. **BREAKING** for MCP clients that relied on
  these modes without Horizon configured.
- **Prune the existing mirror online.** On upgrade, a throttled background job
  SHALL delete external nodes and edges that the narrowed projection no longer
  owns. Ingestion and reads stay up, and nothing blocks startup.

## Impact

- Affected specs:
  - `horizon-egress-topology` (new);
  - `observability-signals` (ADDED: BMP peer session state);
  - `mcp` (ADDED: Horizon-served blast-radius modes);
  - `topology-god-view` (ADDED: egress edge health).
- Affected code:
  - `rust/bmp-collector` (Peer Up/Down publish);
  - EventWriter `analytics_signals.ex` and a new BMP session projection;
  - `horizon_topology.ex`, `external_projection.ex`, `egress_stitch.ex`;
  - in `rust/dgraph-topology`: `external_writes.rs`, `external_reads.rs`, `external_spof.rs` (removed), `types/external.rs`;
  - `topology_atlas_nif`;
  - the web-ng God View Horizon egress overlay and its JS renderers;
  - `mcp/tools.ex`, `api/access.ex` and `horizon_proxy.ex` (allowlist).
- Cross-repo dependency: the Horizon endpoints for shared fate, customer cone and
  per-ASN or per-prefix status are specified and built in
  `carverauto/serviceradar-commercial`. This change consumes them, and MCP reports
  `horizon_not_configured` or `horizon_endpoint_unavailable` until they exist.
- Ships in the same release as, or after, #7164's write-storm fix.
