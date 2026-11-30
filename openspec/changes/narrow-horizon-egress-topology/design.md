## Context

The Horizon topology snapshot is Horizon's view of the Internet around its own
probe sites. Horizon `Vantage` nodes are Horizon probe locations, not this
deployment's routers. Horizon never emits `EGRESSES_TO`. This deployment's side of
the graph exists only through `EgressStitch`, which links an interface to an
`asn:<n>` node. Today the projector mirrors the whole snapshot into Dgraph, so the
graph holds thousands of entities that no Atlas view renders. Each snapshot also
refreshes those entities' leases. That refresh was the write storm.

Consumers of the external graph on staging (`710467d0c0`), and how this change
affects each one:

| Consumer | Needs beyond the egress edge | After this change |
|---|---|---|
| Atlas egress layer (`query_egress_topology`, Atlas NIF, God View overlay) | Up to 3 hops of context | Router -> interface -> upstream ASN, with health |
| MCP `blast_radius`, `multi_hop_trace` | Walk whatever exists | Unchanged code; the graph ends at the upstream ASN |
| MCP `shared_fate_spofs` (`external_spof.rs`) | SaaS targets, transit, IXP and facility paths | Served by Horizon |
| MCP `customer_cone` | AS_REL_PROVIDER/PEER | Served by Horizon |
| `EgressStitch` | Prefix nodes covering our IPs | BMP peer ASN and operator setting first; prefix origin last |
| Horizon status patches (`upsert_external_status`) | Patches only nodes that already exist | Projected upstream ASNs and egress prefixes keep their status |
| SRQL, exposure intelligence, correlation engine | Nothing | Unaffected |

## Goals / Non-Goals

Goals:
- Dgraph holds only this deployment's network and the edge where it meets the
  Internet. Graph size tracks the number of egress interfaces, not the size of the
  Internet.
- Atlas answers "is each egress connection up, and is its upstream healthy?"
- Analyses over the Internet graph run where that graph lives (Horizon).

Non-goals:
- No new Horizon probing or data sources. The Horizon endpoints are specified in
  `serviceradar-commercial`.
- No change to internal topology, mapper discovery or SRQL Horizon entities in
  StarRocks (`add-horizon-srql-entities`).
- SNMP BGP peer state (for example `cbgpPeerState`) is out of scope. BMP is the
  session source. An SNMP fallback can be proposed separately.

## Decisions

### Decision 1: The egress edge is defined by ServiceRadar, not by Horizon
An external entity is projected only when a ServiceRadar-owned fact references it.
There are three such facts:
- an egress interface's upstream ASN, from any of the three derivation sources;
- an egress prefix, meaning a Horizon prefix that covers a global address on an
  egress interface;
- an ASN or prefix named in a status update for one of those.

The projector computes this "egress set" from CNPG interface data and the BMP
session projection, and caches it. Snapshot rows outside the set are acknowledged
without a write.

Alternative considered: filtering inside Horizon per tenant. That was rejected
because Horizon knows nothing about this deployment's interfaces, and the
self-hosted (OSS) path needs the filter even when Horizon serves many consumers.

### Decision 2: Upstream ASN precedence
1. The operator's `egress_upstream_asn` setting always wins.
2. Otherwise, the peer ASN of an established eBGP session from BMP. The session's
   peer address must fall in a subnet on the interface. When several sessions
   qualify, the interface gets one edge per distinct peer ASN.
3. Otherwise, the origin ASN of the longest covering Horizon prefix, which is
   today's behaviour.

The source is recorded on the edge (`topo.egress_source`: `manual`, `bmp`,
`prefix_origin`).

Multihop and loopback eBGP sessions do not match an interface subnet. The operator
setting covers those.

### Decision 3: BMP Peer Up/Down are published by the collector
`process_bmp_message` gets a real `MemoryStore`, so arancini maintains peer state.
That also produces the synthetic withdraws on Peer Down. The collector publishes:
- `arancini.peers.<router_ip>.<peer_asn>` for Peer Up and Peer Down, with the
  router address, peer address, peer BGP ID, peer ASN, local ASN (from the Peer Up
  OPEN), state, reason code and timestamp;
- `sysName` from the Initiation message, to help join the router to a device.

EventWriter `AnalyticsSignals` maps these messages to `peer_up` and `peer_down`
events in `bmp_routing_events`, and promotes them to OCSF as it already does for
the legacy `bmp.events.*` path. A new `bmp_peer_sessions` current-state table,
keyed by (router_ip, peer_ip, peer_asn), records:
- state and last transition;
- last reason;
- the joined device uid and interface uid.

The table lives in CNPG, because session state is control-plane current state.

When the collector reconnects, BMP replays Peer Up for every established session.
So the projection self-heals after a collector restart and needs no snapshot
protocol. A session with no transition for longer than the BMP session's
keepalive horizon is reported `unknown`, never `up`.

### Decision 4: Edge health is a pure function of two inputs

| BMP session | Horizon upstream status | Edge health |
|---|---|---|
| up | none, or no active outage | healthy |
| up | active outage, RTBH on our prefix, or RPKI-invalid on our prefix | degraded |
| down | any | down |
| no session known | active outage | degraded |
| no session known | none | unknown |

This function computes health in one place (Elixir), and both Atlas and MCP use
it. Horizon status is optional: without Horizon, health comes from BMP alone.

### Decision 5: Shared-fate and customer-cone analyses move to Horizon
The MCP modes call new Horizon endpoints through `HorizonProxy`, and the
allowlist gains entries for them. ServiceRadar passes:
- its upstream ASNs and egress prefixes as the query scope;
- the Horizon customer target, when the `horizon-feed` plugin assignment
  configures one.

Horizon returns ASNs, prefixes and paths. ServiceRadar maps them back to internal
devices through its own egress edges. That mapping replaces the
"affected internal devices" step in `external_spof.rs`.

Without Horizon configured, both modes return `horizon_not_configured`. If the
configured Horizon lacks the endpoint, they return `horizon_endpoint_unavailable`.
Neither mode returns an empty result in those cases, because an empty result
would look like "no single points of failure".

### Decision 6: Online prune of the existing mirror
This change follows the rule for warehouse and graph migrations: no lost or late
writes, no API outage, no long startup block, and throttled background work.

A background job deletes, in pages, `ext.*` nodes and `topo.*` external edges
that are outside the egress set. It is paced by a delete budget per interval.
Ingestion and reads continue while it runs, because the projector already writes
only the egress set. The job's watermark is stored, so a restart resumes from it.
Fresh installs have nothing to prune.

The job reports progress as a health event, and finishes with a single summary
log line. Badger reclaims the freed space through its normal value-log GC. No
operator step is required.

## Risks / Trade-offs

- **Atlas loses context beyond one hop.** Atlas will no longer show a provider's
  providers or IXP membership. A Horizon deep link from the upstream ASN gives
  that view, and the Horizon UI has more of it than Atlas ever rendered.
- **BMP is required for session health.** Deployments without BMP get health from
  Horizon status only (`unknown` or `degraded`). This is documented, and Atlas
  shows the source of each health value.
- **The MCP modes need Horizon.** OSS deployments without Horizon lose shared-fate
  and customer-cone results. Without the Internet graph, those results were never
  meaningful there anyway.
- **Subnet match for BMP peers.** The match can attach a session to the wrong
  interface when subnets overlap across VRFs. The join prefers an interface on the
  device that owns the BMP router address, and records ambiguity instead of
  guessing.

## Migration Plan

1. Ship BMP peer publishing and the session projection. This is additive and has
   no consumer yet.
2. Ship the egress-set filter in the projector, the stitch precedence and the
   health function.
3. Ship the Atlas health rendering and the MCP Horizon routing.
4. Ship the online prune job.

These steps can go in one release. Each step is backward compatible with the one
before it. On demo, the operator may instead drop the external projection and let
it rebuild, as a one-time cleanup.

## Open Questions

- Horizon endpoint shapes (request scope, response paths) are settled in the
  `serviceradar-commercial` proposal. This change pins only the fields it needs:
  ASN, prefix, path hops, and the reason a node is a single point of failure.
- Should an egress interface with an operator `egress_upstream_asn` also show BMP
  sessions to other ASNs on it? Proposed: yes, as additional edges marked `bmp`.
