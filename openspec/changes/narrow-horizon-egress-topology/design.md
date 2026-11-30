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
| MCP `shared_fate_spofs` (`external_spof.rs`) | SaaS targets, transit, IXP and facility paths | Served by Horizon after its endpoints deploy |
| MCP `customer_cone` | AS_REL_PROVIDER/PEER | Served by Horizon after its endpoints deploy |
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
- No MCP mode stops working at any point of the rollout.

Non-goals:
- No new Horizon probing or data sources. The Horizon endpoints are specified in
  `serviceradar-commercial`.
- No change to internal topology, mapper discovery or SRQL Horizon entities in
  StarRocks (`add-horizon-srql-entities`).
- SNMP BGP peer state (for example `cbgpPeerState`) is out of scope. BMP is the
  session source. An SNMP fallback can be proposed separately.

## Decisions

### Decision 1: The egress set is defined by ServiceRadar, row by row
An external entity is projected only when a ServiceRadar-owned fact references it:
- an egress interface's upstream ASN, from any of the three derivation sources;
- an egress prefix, meaning a Horizon prefix that covers a global address on an
  egress interface;
- an ASN or prefix named in a status update for one of those.

Eligibility is decided statelessly for each snapshot row:
- A prefix row is in the set when it covers a global address of an egress
  interface. The check uses CNPG interface addresses directly, not what an
  earlier snapshot projected, so it does not matter whether the prefix shard
  arrives before or after the ASN shard.
- An ASN row is in the set when it is an upstream ASN from the operator setting
  or a BMP session, or the origin of an in-set prefix row.
- The `asn:<n>` anchor that a stitch needs is created on demand when the stitch
  is written, even if no snapshot has carried that ASN yet.

The interface addresses and BMP-derived upstream ASNs are cached, and the cache
is invalidated when an interface or session changes. Snapshot rows outside the
set are acknowledged without a write.

An entity can become eligible after its snapshot row has already gone by, for
example when an interface gains an address or a new BMP session appears. The
projector then fetches the entity's current status from Horizon's
`POST /api/v1/egress/status` and writes it, instead of waiting for the next full
snapshot. Until those endpoints are deployed, the entity is written without
status and picks it up from the next snapshot or status update.

Alternative considered: filtering inside Horizon per tenant. That was rejected
because Horizon knows nothing about this deployment's interfaces, and the
self-hosted (OSS) path needs the filter even when Horizon serves many consumers.

### Decision 2: Upstream ASN precedence and edge identity
1. The operator's `egress_upstream_asn` setting always wins.
2. Otherwise, the peer ASN of an eBGP session that BMP has reported, in any
   current state. The session's peer address must fall in a subnet on the
   interface.
3. Otherwise, the origin ASN of the longest covering Horizon prefix, which is
   today's behaviour.

There is one edge per (interface, upstream ASN). Several sessions to the same ASN
on one interface (for example IPv4 and IPv6, or two routers) aggregate onto that
edge. An edge identified by BMP stays while its session is down, so the upstream
renders as down instead of disappearing. It is removed only when the last session
record behind it is retired (Decision 3).

The source is recorded on the edge (`topo.egress_source`: `manual`, `bmp`,
`prefix_origin`).

Multihop and loopback eBGP sessions do not match an interface subnet. The operator
setting covers those.

### Decision 3: BMP sessions, keyed and tied to connection liveness
`process_bmp_message` gets a real `MemoryStore`, so arancini maintains peer state.
That also produces the synthetic withdraws on Peer Down. The collector publishes:
- `arancini.peers.<router_ip>.<peer_asn>` for Peer Up and Peer Down, with the
  router address, BMP peer type, peer distinguisher, peer address, peer BGP ID,
  peer ASN, local ASN (from the Peer Up OPEN), state, reason code and timestamp;
- `arancini.routers.<router_ip>` for the router's BMP connection: `connected` on
  Initiation, `disconnected` on Termination or connection loss, and a periodic
  `connected` liveness message while the connection stays up.

EventWriter `AnalyticsSignals` maps peer messages to `peer_up` and `peer_down`
events in `bmp_routing_events`, and promotes them to OCSF as it already does for
the legacy `bmp.events.*` path. A new `bmp_peer_sessions` current-state table in
CNPG is keyed by (router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn), so
the same neighbour address in two VRFs stays two sessions. It records:
- the last reported state and last transition, and the last reason;
- `confidence`: `live` or `unknown`;
- the joined device uid and interface uid.

Confidence follows the router's BMP connection, not a timer on transitions. A
quiet, stable session stays `live` for as long as its router's connection is up:
- On `disconnected`, or when the router's liveness messages stop (for example
  after a collector crash that never published `disconnected`), every session of
  that router becomes `unknown` and keeps its last reported state for display.
- On reconnect, the router replays Peer Up for every established session, which
  sets those sessions `up` and `live`. A session that is not replayed stays
  `unknown` until it reports a transition or is retired.

A session record is retired when it has been down or unknown continuously for
7 days, or when its router device is deleted. Retiring the last session behind a
BMP-identified egress edge removes that edge.

### Decision 4: Edge health is a pure function of two inputs
Session state for an edge aggregates every live session behind it: `up` when all
are up, `partial` when some are down, `down` when all are down, and `none` when
no session is known or none is live.

| BMP sessions | Horizon upstream status | Edge health |
|---|---|---|
| up | no active outage, no adverse prefix state | healthy |
| up | active outage, RTBH on our prefix, or RPKI-invalid on our prefix | degraded |
| partial | any | degraded |
| down | any | down |
| none | active outage | degraded |
| none | no active outage | unknown |

This function computes health in one place (Elixir), and both Atlas and MCP use
it. Horizon status is optional: without Horizon, health comes from BMP alone.

### Decision 5: Shared-fate and customer-cone analyses move to Horizon, last
The Horizon endpoints ship first, in `serviceradar-commercial`. Until they are
deployed, `shared_fate_spofs` and `customer_cone` keep their current Dgraph
implementations unchanged, so neither mode goes dark during the rollout. Note
that these implementations see less context once the projection narrows, which
is acceptable for that window. The switch to Horizon, and the deletion of
`external_spof.rs`, `query_customer_cone` and their NIF wrappers, happen in a
later step, after the endpoints are available.

After the switch, the MCP modes call Horizon through `HorizonProxy`:
- The scope is the deployment's upstream ASNs and egress prefixes. It goes only to
  the deployment's own configured Horizon. No customer target is sent.
- The existing MCP inputs keep their meaning and bounds: `seed` (the cone's ASN),
  `max_hops` (1..8, default 4, the cone's depth), `limit` (1..200, default 50) and
  `min_targets` (1..200, default 2).
- The MCP route keeps requiring `observability.events.view`, and the new
  `HorizonProxy` allowlist entries require the same permission.

Horizon returns ASNs, prefixes and paths. ServiceRadar maps them back to internal
devices through its own egress edges. That mapping replaces the
"affected internal devices" step in `external_spof.rs`.

Without Horizon configured, both modes return `horizon_not_configured`. If the
configured Horizon lacks the endpoint, they return `horizon_endpoint_unavailable`.
Neither mode returns an empty result in those cases, because an empty result
would look like "no single points of failure".

### Decision 6: Online prune as a recurring, membership-checked sweep
This change follows the rule for warehouse and graph migrations: no lost or late
writes, no API outage, no long startup block, and throttled background work.

A background sweep deletes, in pages, everything external that is outside the
egress set:
- `ext.*` nodes, including `prefix.*` records;
- external `topo.*` edges, including interface attachments to out-of-set
  prefixes and ASNs.

Each delete is conditional. The sweep re-checks egress-set membership for the
page it is deleting, at delete time, so an entity that became eligible after the
page was read is kept.

During a rolling upgrade, old core replicas still run the full projector and
would recreate what the sweep removes. The sweep therefore starts only once every
core replica in the cluster reports the new version. It then runs as a recurring
pass, not a one-shot migration, so a later pass removes anything an old replica
recreated before it stopped.

The sweep is paced by a delete budget per interval. Ingestion and reads continue
while it runs. Its watermark is stored, so a restart resumes the current pass.
Fresh installs have nothing to prune, and a pass that finds nothing out of set is
cheap. The sweep reports progress as a health event, and each pass finishes with a
single summary log line. Badger reclaims the freed space through its normal
value-log GC. No operator step is required.

## Risks / Trade-offs

- **Atlas loses context beyond one hop.** Atlas will no longer show a provider's
  providers or IXP membership. That view belongs to Horizon.
- **BMP is required for session health.** Deployments without BMP get health from
  Horizon status only (`unknown` or `degraded`). This is documented, and Atlas
  shows the source of each health value.
- **The MCP modes need Horizon.** After the switch, OSS deployments without
  Horizon lose shared-fate and customer-cone results. Without the Internet graph,
  those results were never meaningful there anyway.
- **Narrower Dgraph modes before the switch.** Between the projection change and
  the MCP switch, the Dgraph shared-fate and cone modes see only the egress edge.
  They keep working, with less context, until Horizon serves them.
- **Subnet match for BMP peers.** The match can attach a session to the wrong
  interface when subnets overlap across VRFs. The join prefers an interface on the
  device that owns the BMP router address, and records ambiguity instead of
  guessing.

## Migration Plan

1. Ship BMP peer and connection-state publishing and the session projection.
   This is additive and has no consumer yet.
2. Ship the egress-set filter in the projector, the stitch precedence and the
   health function.
3. Ship the Atlas health rendering.
4. Ship the recurring prune sweep.
5. After the `serviceradar-commercial` endpoints are deployed: switch the MCP
   modes to Horizon, add the `HorizonProxy` allowlist entries and the status
   lookup for newly eligible entities, then delete the Dgraph SPOF and cone code.

Steps 1 to 4 can go in one release. Each step is backward compatible with the one
before it.

## Open Questions

- Should an egress interface with an operator `egress_upstream_asn` also show BMP
  sessions to other ASNs on it? Proposed: yes, as additional edges marked `bmp`.
