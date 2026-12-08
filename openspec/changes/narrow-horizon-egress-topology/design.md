## Context

The Horizon topology snapshot is Horizon's view of the Internet around its own
probe sites. Horizon `Vantage` nodes are Horizon probe locations, not this
deployment's routers. Horizon never emits `EGRESSES_TO`. This deployment's side of
the graph exists only through `EgressStitch`, which links an interface to an
`asn:<n>` node. Today the projector mirrors the whole snapshot into Dgraph, so the
graph holds many entities that no Atlas view renders. Each snapshot also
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
- an egress interface's upstream ASN from the operator setting or a BMP session
  (primary or secondary, Decision 2);
- an egress prefix, meaning the most specific Horizon prefix that covers a global
  address on an egress interface, and that prefix's origin ASNs.

The egress set is computed from ServiceRadar data and Horizon's egress status
lookup, never from snapshot rows:
- The operator and BMP upstream ASNs come from CNPG.
- Covering prefixes and their origin ASNs come from Horizon's
  `POST /api/v1/egress/status`. The projector sends this deployment's egress
  interface addresses and its operator and BMP upstream ASNs. For each address
  the lookup returns the most specific covering prefix, its observed origin ASNs,
  the prefix status and the attributes and status of those ASNs, or
  `not_covered`; it also returns attributes and status for each upstream ASN sent.

The projector runs the lookup when the egress addresses or upstream ASNs change
and once per snapshot generation, and writes every newly eligible prefix, origin
ASN and upstream ASN with the attributes and status the lookup returned. A
covering prefix and its origin ASN are therefore projected together, whatever
order snapshot shards arrive in and whether or not an earlier snapshot projected
them. The `asn:<n>` anchor a stitch needs is created when the stitch is written.

Snapshot rows refresh entities that are already in the set and are otherwise
acknowledged without a write. When the lookup fails, the projector keeps the last
successful result and retries; it never widens the projection.

Alternative considered: filtering inside Horizon per tenant. That was rejected
because Horizon knows nothing about this deployment's interfaces, and the
self-hosted (OSS) path needs the filter even when Horizon serves many consumers.
The lookup only answers questions about addresses and ASNs ServiceRadar names.

### Decision 2: Upstream ASN precedence and edge identity
Precedence selects the primary upstream of an interface:
1. The operator's `egress_upstream_asn` setting always wins.
2. Otherwise, the peer ASNs of eBGP sessions that BMP has reported, in any
   current state. The session's peer address must fall in a subnet on the
   interface.
3. Otherwise, the origin ASN of the longest covering Horizon prefix, which is
   today's behaviour.

Edges from the winning source are flagged primary (`topo.egress_primary`). When
the operator setting wins, BMP-observed sessions to other ASNs on the same
interface remain as separate secondary edges with source `bmp`. A prefix-origin
edge is written only when neither the operator setting nor BMP applies.

There is one edge per (interface, upstream ASN). Several sessions to the same ASN
on one interface (for example IPv4 and IPv6, or two routers) aggregate onto that
edge, including the edge to the operator's ASN. A BMP edge, primary or secondary,
stays while its sessions are down, so the upstream renders as down instead of
disappearing. It is removed only when the last session record behind it is
retired (Decision 3). The egress set and the prune (Decision 6) include the ASNs
of primary and secondary edges alike.

The source is recorded on the edge (`topo.egress_source`: `manual`, `bmp`,
`prefix_origin`).

Multihop and loopback eBGP sessions do not match an interface subnet. The operator
setting covers those.

### Decision 3: BMP sessions, keyed and tied to connection liveness
`process_bmp_message` gets a real `MemoryStore`, so arancini maintains peer state.
That also produces the synthetic withdraws on Peer Down. The collector publishes:
- `arancini.peers.<router_ip>.<peer_asn>` for Peer Up and Peer Down, with the
  router address, BMP peer type, peer distinguisher, peer address, peer BGP ID,
  peer ASN, local ASN (from the Peer Up OPEN), state, reason code, timestamp and
  the connection id (below);
- `arancini.routers.<router_ip>` for the router's BMP connection: `connected` on
  Initiation, `disconnected` on Termination or connection loss, and a periodic
  `connected` liveness message while the connection stays up. Every message
  carries a connection id that the collector generates when it accepts the TCP
  connection; liveness messages repeat the current id.

Delivery is wired end to end:
- Both subject families (`arancini.peers.>`, `arancini.routers.>`) are added to
  the subjects of the collector's existing `ARANCINI_CAUSAL` stream.
- The collector's NATS publish allowlist, both the static user in
  `_nats_static_users.tpl` and the edge grant in
  `managed_component_nats_permissions.ex`, gains exactly those two subject
  families and nothing broader.
- EventWriter consumes both: peer messages feed the events table and the session
  projection; router messages drive session confidence.

EventWriter `AnalyticsSignals` maps peer messages to `peer_up` and `peer_down`
events in `bmp_routing_events`, and promotes them to OCSF as it already does for
the legacy `bmp.events.*` path. A new `bmp_peer_sessions` current-state table in
CNPG is keyed by (router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn), so
the same neighbour address in two VRFs stays two sessions. It records:
- the last reported state and last transition, and the last reason;
- `confidence`: `live` or `unknown`;
- the joined device uid and interface uid.

Confidence follows the router's BMP connection, not a timer on transitions. A
quiet, stable session stays `live` for as long as its router's connection is up
and the session has fresh evidence since the router last connected:
- On `disconnected`, every session of that router becomes `unknown` and keeps
  its last reported state for display. When the router's liveness messages stop
  (for example after a collector crash or consumer stall), the router
  transitions to `lapsed` and its sessions become `unknown`; if non-stale
  liveness later resumes on that same connection id, the router returns to
  `connected` and sessions from that connection id return to `live`.
- A `connected` message with a new connection id for a router invalidates all
  prior session evidence for that router: its sessions become `unknown`, even if
  no `disconnected` was ever delivered (for example a collector crash followed by
  a quick reconnect). While the router is `connected`, a `connected` or
  `heartbeat` message repeating the current id refreshes liveness without
  changing sessions.
- Peer notifications carry the same connection id as the router messages of the
  connection they were received on. The session projector discards any router or
  peer event whose connection id is not the router's current connection, unless
  JetStream `stream_seq` ordering proves a peer notification belongs to a newer
  connection whose router `connected` event on the separate consumer has not yet
  been applied, so a redelivered or late event from an earlier connection never
  counts as evidence and never invalidates evidence from the current one.
- On the new connection, the router replays Peer Up for every established
  session, which sets those sessions `up` and `live`. A session that is neither
  replayed nor reports a fresh transition on the new connection stays `unknown`
  until it does or is retired.

A session record is retired when it has been down or unknown continuously for
7 days, or on a non-merge deletion of its router device (merge tombstones
re-join to the surviving device instead of retiring). Retiring the last session
behind a BMP-identified egress edge removes that edge.

A committed session change that adds the first session behind a (interface, ASN)
pair, or retires the last one, calls the existing
`EgressStitch.reconcile_device/1` for the interface's device after commit, the
same way inventory changes do today. This keeps Atlas edges current on
deployments that receive no Horizon snapshots.

### Decision 4: Edge health is a pure function of two inputs
Session state for an edge aggregates the live sessions behind it: `none` when
that set is empty (no session known, or none live), otherwise `up` when all are
up, `down` when all are down, and `partial` when some are down and some are up.

| BMP sessions | Horizon upstream status | Edge health |
|---|---|---|
| up | no active outage, no adverse prefix state | healthy |
| up | active outage, RTBH on our prefix, or RPKI-invalid on our prefix | degraded |
| partial | any | degraded |
| down | any | down |
| none | active outage | degraded |
| none | no active outage | unknown |

This function computes health in one place (Elixir) for Atlas. Horizon status is optional: without Horizon, health comes from BMP alone.

### Decision 5: Shared-fate and customer-cone analyses move to Horizon, last
The Horizon endpoints ship first, in `serviceradar-commercial`. Until they are
deployed, `shared_fate_spofs` and `customer_cone` keep their current Dgraph
implementations unchanged, over the full projection, so neither mode goes dark
during the rollout. The switch to Horizon is a prerequisite for narrowing the
projection: the egress-only filter and the prune sweep (Decision 6) ship only
after it, because they remove the SaaS targets and AS-relationship edges the
Dgraph implementations read. The deletion of `external_spof.rs`,
`query_customer_cone` and their NIF wrappers comes last.

After the switch, the MCP modes call Horizon through `HorizonProxy`:
- The scope is the deployment's upstream ASNs and egress prefixes. It goes only to
  the deployment's own configured Horizon. No customer target is sent.
- The existing MCP inputs keep their meaning and bounds: `seed` (the cone's ASN),
  `max_hops` (1..8, default 4, the cone's depth, sent as Horizon `max_depth`,
  which is at most 8), `limit` (1..200, default 50) and `min_targets` (1..200,
  default 2). MCP keeps today's normalization in `API.Access`: out-of-range values
  are clamped to the maximum and missing, nonpositive or non-integer values take
  the default, before the request reaches the forwarding boundary. No MCP request
  accepted today becomes rejected.
- The MCP route keeps requiring `observability.events.view`, and the new
  `HorizonProxy` allowlist entries require the same permission.

Scope is enforced at the one boundary both entry points share. For the egress
status, shared-fate and customer-cone endpoints, `HorizonProxy` builds the
request body itself: it constructs the ASN, prefix and address scope from this
deployment's egress data, rejects a request that carries caller-supplied scope or
customer-target fields or a non-empty URL query string, and validates `seed`,
`max_hops`, `limit` and `min_targets` against the bounds above; a direct HTTP
proxy request outside them is rejected. All supported
inputs travel in the constructed body. The HTTP proxy controller therefore
cannot forward arbitrary ASNs or prefixes under the deployment's Horizon
credential.

Horizon returns ASNs, prefixes and paths. ServiceRadar maps them back to internal
devices through its own egress edges. That mapping replaces the
"affected internal devices" step in `external_spof.rs`.

Without Horizon configured, both modes return `horizon_not_configured`. If the
configured Horizon lacks the endpoint, they return `horizon_endpoint_unavailable`.
There is no runtime readiness gate on the configured Horizon. The minimum
Horizon version is the first release that ships
`add-horizon-egress-scoped-analyses`; we deploy it before step 2, and the docs
state it as a requirement. The narrowing gate remains the all-replicas version
gate.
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

The sweep ships with the egress-only filter, after the MCP switch (Decision 5).
The [projection rollout gate](specs/horizon-egress-topology/spec.md#requirement-egress-only-horizon-graph-projection)
reuses the existing all-replicas version check and includes the web-ng replicas
that serve MCP, preserving the inputs to the Dgraph analyses during rollout.
It never deletes on a stale lookup result: a delete whose eligibility depends on
the egress status lookup is deferred until the lookup has succeeded for the
current egress inputs (addresses and upstream ASNs). After an input change, or
while Horizon is failing, those deletes wait for a later pass.

Old core replicas can still write out-of-set entities during a rolling upgrade.
Recurring passes remove anything an old replica recreated before it stopped.

The sweep is paced by a delete budget per interval. Ingestion and reads continue
while it runs. Its watermark is stored, so a restart resumes the current pass.
Fresh installs have nothing to prune, and a pass that finds nothing out of set is
cheap. Each pass finishes with a single summary log line. Badger reclaims the freed space through its normal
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
- **Subnet match for BMP peers.** The match can attach a session to the wrong
  interface when subnets overlap across VRFs. The join prefers an interface on the
  device that owns the BMP router address, and records ambiguity instead of
  guessing.

## Migration Plan

1. BMP peer and connection-state publishing with its stream, permission and
   EventWriter wiring; the session projection; the stitch precedence; the health
   function; and Atlas health rendering, all on the current full projection.
   This is additive.
2. After the `serviceradar-commercial` endpoints are deployed: add the scoped
   `HorizonProxy` allowlist entries and switch the MCP modes to Horizon.
3. Only after step 2: ship the egress-only projection filter, with the egress
   status lookup, and the recurring prune sweep under the gate in Decision 6.
4. Delete the Dgraph SPOF and cone code.

Narrowing and pruning MUST NOT ship before the MCP switch. Each step is backward
compatible with the one before it.
