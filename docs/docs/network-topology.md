---
title: Network Topology
---

# Network Topology

The Network Topology view is the high-density topology experience for large
graphs with causal blast-radius overlays. The overview renders server-authored
world tiles fetched by zoom level; drill-down opens bounded ELK detail scenes.

## Feature Flag

The Network Topology view is controlled by:

- `SERVICERADAR_GOD_VIEW_ENABLED=true|false`

Runtime behavior:

- `false` (default): `/topology` is hidden/disabled.
- `true`: `/topology`, the topology channel stream, and the world-tile and
  latest-snapshot endpoints are available.

### Serving model

The overview is a quadtree of world tiles over a persisted, versioned radial
ELK layout. The background worker composes bounded ELK batches before publishing
coordinates; individual tiles never run their own layout. Additions that leave
the trusted parent tree unchanged preserve existing internal positions. A change
to that tree, including deletion of a connected endpoint, stages a fresh layout
under a new layout version and keeps the accepted world until that replacement
activates. After wireless association selection, stable identifiers break ties
between equally trusted eligible edges regardless of observation time. A refresh
that makes a stale attachment current can still change the parent tree.

A successful canonical graph rebuild requests immediate Atlas reconciliation.
If a reconciliation is scheduled for later, Atlas advances that same job so it
is due immediately. If no job is pending, Atlas queues one for immediate
execution. Rebuilds during execution are coalesced into a follow-up if the
running job has already recorded its request. Without a newer request, the next
reconciliation is due 15 minutes after the last successful one.

An operator relayout or a staged layout upgrade can also replace the coordinate
space. Arrow tiles stay bounded; the
[binary path audit](https://github.com/carverauto/serviceradar/blob/staging/docs/topology-binary-path-audit.md) records the remaining
producer and browser copies and the scale evidence still missing.
The optional [bitmap membership protocol](https://github.com/carverauto/serviceradar/blob/staging/docs/topology-bitmap-protocol.md) uses
server-side set queries and bounded binary row overlays without changing tile geometry.
The client fetches only the tiles in the viewport, keyed by
`layout_version`/`z`/`x`/`y`, and renders schema-3 Arrow batches; telemetry
(health and interface rates) rides a separate per-tile overlay so geometry
tiles stay cached. Zoom reveals aggregates first, then backbone, infrastructure
and endpoints, subject to density limits. Large populations remain navigable
as groups rather than requiring every device or label on screen at once.
On the map, Reset view fits the active devices when Internet Egress / Horizon
is off. With the layer on, Reset view fits the full topology world so upstream
peers beyond the active-device bounds are visible. Toggling the layer from
Home refits the map to the corresponding bounds, even after a resize. Toggling
from a manually positioned map or an open detail scene preserves that view.
Searching for a device resolves its world
coordinates and flies to them; opening a device or attachment group enters a bounded ELK detail scene
and returns to the tile map on exit. These bounded map pages reuse the radial
overview projection, including real attachment fans; older detail payloads
without that profile retain their layered layout.

Hovering or clicking a link on the tiled overview shows its endpoints (plus
represented link count when bundled), link type (Physical Link, Internet
Egress, Logical Link, WireGuard Tunnel, Hosted Link, Endpoint Link, or Inferred
L2, marked Last known when stale), live measured traffic rate when eligible
(suppressed for stale, inferred, or partially filtered links), and Horizon
egress metadata (interface, speed, source, health, and measured RTT/loss) for
external links. On an unfiltered map, hovering an edge fetches bounded
authorized link details after a short delay (cancelling on hover-out, camera
movement, or layer and scene changes) to update the tooltip in place with
interface pairs and negotiated link speed; filtered maps skip detail fetches.

The overview's "devices" total counts all active nodes in the published world,
including external upstream autonomous systems when present.

The tiled world reads Dgraph's admitted topology view, including fresh and
last-known stale attachment, hosted and inferred evidence alongside the canonical
backbone. Atlas prefers a human-readable name, then a human-readable hostname.
Otherwise, it ranks the primary IP and any IP literals in the name or hostname
using inventory address preference. A usable IPv4 ranks first, followed by
global IPv6, unique-local IPv6, and link-local addresses. The primary IP wins
ties. Without a usable address, Atlas falls back to the normalized MAC and
then the inventory ID. The separate canonical traversal API
remains backbone-only. Overview routes follow the preferred physical-first forest.
When a switch learns both a hypervisor and its guest through the same uplink,
Atlas prefers the host uplink over the guest observation when freshness and
topology rank are equal and the guest has current placement evidence.

Radial detail pages prefer fresh links from the published tree when both
devices appear on the page. Where that tree is incomplete or unavailable,
the layout favors current hosting links over learned endpoint observations.
When Atlas can identify the guest, it keeps a switch observation outside
the published tree as a cross-link, even if the host's uplink is off the page.

Each wireless client gets at most one wireless parent across all its radios.
Atlas selects the most recent non-stale association. If all associations are
stale, none qualifies. This prevents a client from joining two access points.
Mesh and physical bridge links remain eligible. Retained cross-links, including
guest observations and older wireless associations, remain available in bounded
details. Zoom changes grouping and label admission without moving devices.

## Rollout Guidance

Recommended rollout order:

1. Enable in a non-production environment first.
2. Validate stability and performance.
3. Enable broader environments only after SLO validation.

For Helm-based deployments:

- Set `webNg.extraEnv.SERVICERADAR_GOD_VIEW_ENABLED: "true"` in the target values file.

## Dgraph topology store

Mapper evidence stays in CNPG (`mapper_topology_links`). Dgraph is the only
topology graph: every topology write and read (mapper links, interfaces,
management relations, risk scalars, MTR paths, canonical rebuild, telemetry
refresh, ServiceRadar Atlas, SRQL `in:graph` / `in:device_graph`, and the causal
hydrator) uses it. There is no alternative backend and no fallback. A Helm
release without Dgraph (`dgraph.enabled=false` and no `dgraph.external.host`)
fails to render. If core starts without a resolvable Dgraph endpoint, it logs
an error once and drops topology writes until the endpoint resolves.

### Canonical reconciliation

Core's `TopologyGraph.rebuild_canonical_links_from_current/0` reconciles the
policy-approved mapper evidence and existing canonical edges in Dgraph through
the typed replacement API. It preserves directional interface attribution,
existing canonical telemetry, and observation timestamps. Retained edges
participate in same-port conflict resolution with their stored support rank.
Reconciliation retains the starvation and mass-deletion guards for stale
pruning. Its input fingerprint and heartbeat persist in CNPG
(`runtime_topology_projection_meta`), so an unchanged topology is not rewritten.

Reconciliation reads its inputs in pages of at most 256 edges from one Dgraph
snapshot, and resolves the interfaces those edges name by key in chunks of the
same size, so no response grows with the inventory. A page or chunk that is
still too large for the gRPC receive limit is retried at half the size. If any
page fails, the read fails as a whole and that run writes and prunes nothing:
the pruning decision is only ever made from a complete read.

Stale pruning and `in:device_graph` follow the inventory too and are bounded the
same way. Stale pruning ages edges a few thousand at a time, one transaction per
page, so a large backlog of aged edges is cleared across several transactions
and a repeat finishes anything a failure left behind. `in:device_graph` pages
the device's own ports and edges, and reads from each neighbour only the port
an edge names instead of the neighbour's whole port list. A query passed to
`in:graph` is sent as written: give a broad one `first:` and `after:`.

Every outcome is recorded as the `topology-canonical-rebuild` core health
check. A failed reconciliation turns it `unhealthy` with the failure reason,
which opens an alert through the seeded `core_health_check_unhealthy` rule,
and the next completed (or unchanged) reconciliation returns it to `healthy`.
While it is unhealthy, ServiceRadar Atlas and every other reader of canonical
edges keep showing the last reconciled topology. Core also logs
`Canonical topology rebuild failed: <reason>` for each failed run.

### Projection lag

Mapper ingestion commits interface and topology evidence to CNPG first, inside
the result-ingestion lane's worker budget. The Dgraph write runs afterwards as
a `TopologyProjectionWorker` job on the `topology_projection` Oban queue
(`OBAN_QUEUE_TOPOLOGY_PROJECTION`, default 2 per core node). A slow or
unavailable Dgraph therefore delays the graph instead of timing the mapper
result out.

Indexed Sysmon host interfaces use the same projection. After Core commits
an interface write, it queues the projection for the device that received
the write. The device's **Interfaces** tab can therefore show the interface
before Dgraph links it to the host. Stale or coalesced observations and
rolled-back writes queue no job. Sysmon can update the MAC of a host-owned
interface when an adapter is replaced, but preserves a MAC supplied by Mapper.

Topology views read the graph, so they trail the CNPG interface and evidence
tables by the job's queue wait plus its run time. One device's interfaces are
written in one Dgraph request, and that device's links in two (endpoints, then
edges), however many interfaces or links it carries.

Each projection job is one device and carries that device id only. When it
runs it reads the current committed discovered interfaces (including aliases)
and mapper topology links for that device, and rewrites that device's graph
state through the same batched writes. The newest of that device's link rows
that sets a field owns its IP and interface fields. For each link the job also
creates the neighbor vertex, the neighbor interface and the edge, and writes
the neighbor device's IP and name and the neighbor interface name the reporting
device observed when it has them; a missing value never erases a known one. A
retry of an older job therefore leaves the graph equal
to that device's latest CNPG rows, including when it runs after a newer job has
already completed. A newer result for the same device replaces a job that has
not started, so a pending backlog collapses to one run per device. Oban keeps at
most one pending job per device; an executing job is not pending, so a result
that lands during a run still schedules the next one. Each graph statement
commits on its own. When a job reads the device's rows it records a watermark
(an md5, computed in SQL, of the full content of the device's interface rows
and of its link rows, so any change to, addition of or removal of a row
changes it), and after a successful projection it reads the watermark again. If it
changed, because a write landed during the run or another run for the device
read newer rows and finished first, the job schedules one follow-up projection
for the device. Every run writes what it read, including a report identical to
an earlier one, so the graph converges to the newest committed rows whichever
core node runs each job.
A job reads only links observed at or after the stale-link cutoff that pruning
uses, so retained rows older than that are neither re-projected nor a reason
for a follow-up. The graph-wide passes (global stale-evidence pruning and the
canonical rebuild) run in a separate `TopologyGlobalPassWorker` job on the same
queue. Each projection schedules it 30 seconds ahead, and it is unique while
pending, so a burst of device projections runs the passes once. A failed projection is logged,
reported as an Oban job exception, and retried with backoff. The ingestion
runtime metrics
(`metrics.ingestion_lanes`) carry a `topology_projection` lane (scheduled,
coalesced, accepted, not accepted and failed projections, with `queue_wait_ms`
and `duration_ms`) and a `dgraph` lane (every Dgraph call's outcome, timeouts
and retries, with `duration_ms` and `queue_wait_ms`).

### Horizon projection lag

Once the cluster-wide rollout gate (`EgressRolloutGate`) confirms every serving
`core` and `web-ng` replica serves the Horizon-backed MCP modes, Horizon
projection narrows to the deployment's egress set: upstream ASNs (from operator
settings and BMP sessions) and the covering egress prefixes plus their origin
ASNs resolved via Horizon's `POST /api/v1/egress/status` lookup (chunked to 64
entries per list and cached by input fingerprint and snapshot generation,
preserving the last successful result on failure without widening the
projection). Newly eligible egress entities are written directly from lookup
results; snapshot shards refresh only in-set `ASN` and `Prefix` nodes, while
out-of-set snapshot rows, non-egress kinds, snapshot edges, and out-of-set
status patches are acknowledged without a graph write.

Horizon acknowledges snapshot shards without writing to the graph if they
arrive after their generation time plus TTL. If a shard expires during
processing, completed chunks remain in the graph and expired chunks are discarded.
Entity leases use the later of the observation and snapshot generation times,
plus the TTL, so an older observation can remain current when a fresh snapshot
still includes it. Stored expiries carry an extra TTL of slack and renew once
the asserted expiry reaches the stored one, and stale external topology pruning
runs every 15 minutes by default.

Once every serving `core` replica also runs the egress-only projector, a
recurring online prune sweep (`ExternalPruneSweep`) removes out-of-set external
nodes, Horizon-written prefix records, and external edges in UID-paginated,
delete-budgeted steps. Each delete re-checks egress-set membership at delete
time, defers lookup-dependent deletes while lookup is stale or failing, and
persists its watermark in CNPG (`runtime_topology_projection_meta`) so restarts
resume without re-scanning deleted ranges.

Before projection narrowing activates, small external edge telemetry changes
between lease refreshes are suppressed (`avg_rtt_us` shifts below 1 ms or 10%,
and `loss_pct` shifts below 0.5 percentage points, except transitions to or
from 0). Material changes write immediately, and due lease refreshes flush the
exact latest values.

Full egress stitch reconciliation starts at least five minutes apart by
default. Snapshot triggers received during the interval are combined into one
follow-up pass, so stitched links can trail the external topology.

### Dgraph superuser credentials

With the in-chart cluster (`dgraph.enabled=true`), the `groot` password is
generated into the Dgraph ACL Secret alongside the ACL HMAC key, and the
post-install Job `serviceradar-dgraph-acl-bootstrap` rotates the cluster off
Dgraph's well-known default before the schema Job runs. Application pods and
both Jobs read it through `DGRAPH_PASSWORD`; nothing embeds a literal password.

An external cluster (`dgraph.enabled=false` with `dgraph.external.host`) is not
provisioned by this chart, so an ACL credential for it must already exist as a
Secret in the namespace: point `dgraph.external.credentialsSecret` (and
`credentialsKey`, default `password`) at it, with `dgraph.external.username`
naming the ACL user. Leave `credentialsSecret` empty to dial an external
cluster that has ACL disabled. A password is never a chart value, because
`graph.env` renders into the Deployment spec.

### Dgraph Alpha readiness and recovery

With the in-chart Dgraph cluster (`dgraph.enabled=true`), each Alpha pod uses
HTTPS `GET /probe/graphql` for its Kubernetes readiness probe and
`GET /health?live=1` for liveness. An Alpha that is still bootstrapping,
lagging Raft consensus, or unable to answer reads fails `/probe/graphql` and is
automatically removed from the `<release>-dgraph-alpha` Service endpoints so
queries, `serviceradar-dgraph-acl-bootstrap`, and `serviceradar-dgraph-schema`
route only to healthy peers while liveness avoids crash-looping a catching-up
follower.

Both `post-install` and `post-upgrade` hook Jobs
(`serviceradar-dgraph-acl-bootstrap` and `serviceradar-dgraph-schema`) enforce
per-request timeouts and a 600-second Job deadline (`activeDeadlineSeconds`) so
a stalled Alpha replica cannot block a Helm install/upgrade or ArgoCD sync
indefinitely.

If an Alpha pod remains `0/1 Ready` with its `max_assigned` timestamp stuck
behind healthy peers (checked via `GET https://localhost:8080/health` on each
Alpha) after quorum is otherwise healthy (for example, 2 of 3 Alphas `1/1 Ready`):

1. Confirm the remaining replicas are healthy and hold Raft quorum.
2. Delete the stuck Alpha pod first to check whether a clean restart triggers
   snapshot catch-up from the leader.
3. If the replica stays behind leader log compaction after restart, scale down
   or remove the stuck member from Zero (`/removeNode?id=<raft-id>&group=1`),
   delete its PersistentVolumeClaim (`datadir-<alpha-pod>`), and let the
   StatefulSet recreate the pod with a clean volume so it rejoins from a leader
   snapshot.

### Dgraph reset

The canonical topology is derived from evidence. To rebuild it, reset mapper
evidence with the existing topology-evidence cleanup (CNPG
`mapper_topology_links` stays the source of truth; never `drop_all` on Dgraph)
and let the next mapper cycle and canonical reconciliation repopulate Dgraph.

`in:graph` / `in:graph_dql` and `in:device_graph` query Dgraph;
`in:graph_cypher` was retired with AGE. The entities are described in the
[SRQL Language Reference](./srql-language-reference.md).

## Operator Controls

Primary controls in the Network Topology view:

- Zoom mode (`auto`, `world`, `region`, or `detail`)
- Health toggles (`unavailable`, `healthy`, `unknown`)
- **Links** and **Traffic** control link geometry and the traffic overlay.
- **Inferred** shows current inferred connections by default in overview and detail.
- **Last known** is off by default. Turn it on to inspect retained stale links
  in gray. Stale inferred links require both **Inferred** and **Last known**.
- **Internet Egress / Horizon** controls the Internet egress layer.

Interpretation:

- `healthy`: last observed available
- `unavailable`: last observed unavailable
- `unknown`: not yet observed

Health is availability only, independent of geometry and causality; it does not
imply a causal `root_cause`/`affected` status.

### Internet egress layer

When enabled, the Internet Egress / Horizon layer renders direct
`router -> egress interface -> upstream ASN` (`EGRESSES_TO`) connections, with
one edge per `(interface, upstream ASN)`.

When Atlas places new external nodes linked to a single internal gateway, it
prefers a nearby cell outside the LAN component where each new link from that
gateway crosses the fewest internal links and devices, avoiding physical links
first. Atlas uses its usual disjoint external placement when no nearby cell is
free or when the layer links to multiple internal gateways. Existing external
nodes keep their positions unless their gateway links are obstructed and a
strictly cleaner nearby cell exists. Atlas then moves the external layer within
the same layout version; internal positions do not change.

Per egress interface, `EgressStitch` selects the primary upstream
(`topo.egress_primary: true`) using the first source that applies:

1. `manual`: operator-configured `egress_upstream_asn` on interface settings
   (or device tags when `internet_egress` is enabled).
2. `bmp`: matched eBGP peer ASNs from `platform.bmp_peer_sessions` in any
   current state (see [BMP Ingest](./bgp-routing.md#bmp-ingest)).
3. `prefix_origin`: origin ASN of the longest covering Horizon prefix for the
   interface's global IP address.

Each stitched edge records its source in `topo.egress_source` (`manual`, `bmp`,
or `prefix_origin`). When `manual` wins, BMP sessions to other ASNs on the same
interface remain as secondary `bmp` edges (`topo.egress_primary: false`). A
`prefix_origin` edge is written only when neither `manual` nor `bmp` applies.
BMP edges stay while their sessions are down and are removed only when the last
session record behind them is retired. `egress_vantage_id` is deprecated in
favor of `egress_upstream_asn` and is retained only as a non-primary legacy
edge.

Egress edge health (`healthy`, `degraded`, `down`, or `unknown`) is computed
from live BMP sessions behind the edge and optional Horizon upstream ASN and
egress prefix status:

| Live BMP sessions | Horizon status | Edge health |
|---|---|---|
| `up` (all live sessions up) | No active outage and no adverse egress prefix state | `healthy` |
| `up` (all live sessions up) | Active upstream outage, RTBH on an egress prefix, or RPKI-invalid egress prefix | `degraded` |
| `partial` (some up, some down) | Any | `degraded` |
| `down` (all live sessions down) | Any | `down` |
| `none` (no sessions, or none live) | Active upstream outage | `degraded` |
| `none` (no sessions, or none live) | No active upstream outage | `unknown` |

Upstream ASN nodes aggregate their incident egress edges using
`down > degraded > healthy > unknown`. Horizon status is optional: without
Horizon configured, edge health comes from BMP session state alone (`healthy`,
`degraded`, `down`, or `unknown` when no live BMP sessions exist). Without BMP,
edge health comes from Horizon status alone (`degraded` during an active
upstream outage, `unknown` otherwise). Tooltips and detail panels show each
contributing health source (`bmp` session state, counts, and last transition
timestamp; `horizon_outage`; `horizon_prefix`) and explicitly display
`No BGP session data available` when no live BMP session data exists for the
edge.

### Horizon-dependent MCP modes

The `topology_blast_radius` MCP tool splits its modes between Dgraph and
Horizon:

- `blast_radius` and `multi_hop_trace` query Dgraph directly and traverse the
  projected graph (ending at direct upstream ASNs once egress-only projection
  is active).
- `shared_fate_spofs` and `customer_cone` require a configured Horizon upstream
  and run through `HorizonProxy` (`POST /api/horizon/v1/egress/shared-fate` to
  Horizon `POST /api/v1/egress/shared-fate`, and
  `POST /api/horizon/v1/egress/customer-cone` to Horizon
  `POST /api/v1/egress/customer-cone`). Both require `observability.events.view`.

For these endpoints, `HorizonProxy` assembles the deployment's ASN, prefix, and
address scope server-side from ServiceRadar egress data, rejects caller-supplied
scope fields, customer-target fields, and non-empty URL query strings, and
enforces parameter bounds (`max_hops` `1..8` sent as `max_depth`, `limit`
`1..200`, `min_targets` `1..200`; `customer_cone` requires `seed` to belong to
the deployment's egress ASN scope). ServiceRadar maps Horizon's returned ASNs
back to internal devices using its own egress edges.

Without Horizon configured, both modes return `horizon_not_configured`. If the
configured Horizon does not serve the egress endpoints, both return
`horizon_endpoint_unavailable` (neither returns an empty result, which would
falsely imply zero single points of failure or an empty customer cone).

**Minimum Horizon version**: egress-only projection (`POST /api/v1/egress/status`)
and the Horizon-backed MCP modes (`POST /api/v1/egress/shared-fate`,
`POST /api/v1/egress/customer-cone`) require a Horizon release that ships the
egress-scoped analysis APIs (Horizon `0.1.0` with
`add-horizon-egress-scoped-analyses` or later; confirm the `Egress` operations
appear in `/api/v1/openapi.json` on your Horizon origin). See
[MCP Integration](./mcp-integration.md) and
[Horizon control-plane proxy](./api-reference.md#horizon-control-plane-proxy)
for request and error details.

## Known Limitations

- Rendering requires WebGPU; unsupported clients receive an error rather than a fallback renderer.
- Performance depends on browser/GPU capability. Authenticated million-device product acceptance remains pending.
- Large revisions may be dropped under budget pressure to preserve interaction responsiveness.
- Causal confidence is bounded by telemetry quality/completeness.

## Telemetry and Signals

### Link traffic

World tiles and bounded detail pages share one interface rate reader. It
uses StarRocks when enabled and CNPG otherwise. When warehouse writes are
enabled, Atlas skips frozen CNPG history.

Fresh interface rates can animate an existing physical uplink or
an inventory-verified dedicated attachment, guest port, WireGuard peer, or WAN
egress. Interfaces must be exclusive across the published world, including
claims from links outside the current tile or page. A wired attachment uses the host
NIC, a running single-NIC Proxmox guest uses its host-side TAP or veth, and a
WAN egress uses the router port. Receives on the host-side guest port represent
traffic sent by the guest. WireGuard needs matching, exclusive interfaces at
both ends and remains a logical link.

Current SNMP-L2 forwarding observations can corroborate the ports of an
existing unindexed switch cable. Shared ports, unresolved bindings, and stale
or inferred links contribute no measured traffic. Counter samples cannot
create links.

Eligible existing link bindings can use measured counters from
[Sysmon network collection](./sysmon-profiles.md#network-interface-filtering),
including host-side guest-port counters, through the same shared reader.

When both directions have measured traffic and only one has a packet rate,
Atlas animates both directions. It weights the two streams by their bit rates
if both are available. With only a packet rate in one direction and only a bit
rate in the other, the streams get equal visual weight. This weighting leaves
the reported rates and totals unchanged.

A fully selected bundle can animate its measured contribution even when some
selected bindings have no telemetry. Complete totals remain unknown and observed
coverage is reported separately. Bundles with unselected membership do not
animate; rates are never extrapolated across telemetry pages.

With **Traffic** on, unfiltered neighborhoods and member pages refresh each
link's directional rates separately from the layout. Atlas matches measurements
to the links on the open page and never divides a map bundle's traffic among
its members. Switching pages cancels the previous refresh. A failed refresh
clears the overlay without moving the camera or changing the links. Older
snapshots without overlay support still open.

On detail pages, packet and byte rates expire independently in each direction.
Only fresh, positive measurements animate. When only byte counters are
available, the link can animate and its tooltip omits the packet rate.
A measured zero appears as
`0 pps` and a positive rate below one packet per second appears as `<1 pps`.

### Canonical graph telemetry refresh

Link traffic shows packets per second (pps) and bits per second (bps), derived
from cumulative interface counters. Each interval uses two samples from the
same collector and metric series within the last 30 minutes; octet rates are
converted to bits per second. For each device/IP, interface and metric, the
freshest producer is selected before validating its interval. A reset, negative
sample, invalid interval or single sample yields no rate; it does not fall back
to an older collector's traffic.

Both telemetry backends use the shared SRQL-compatible wrap and plausibility
rule in `ServiceRadar.Analytics.StarRocks.MetricConsumers.counter_rate_sql/1`.
CNPG supplies the producer's `max_counter_rate_per_second` metadata when present.
The StarRocks reader has no producer ceiling, so it uses the rule's default
32-bit wrap bound and rejects 64-bit decreases. A decrease without enough
metadata to distinguish a plausible 32-bit wrap from a reset can still be
interpreted as a wrap.

Telemetry refresh updates only existing canonical Dgraph edges' directional
traffic, capacity and telemetry eligibility. It preserves discovery evidence,
`last_seen` and endpoints, and cannot recreate a pruned edge.

### Operational metrics

The Network Topology view emits operational telemetry for:

- Snapshot build latency
- Snapshot payload size
- Snapshot dropped count
- Snapshot error count

Use these metrics to validate rollout health and SLO readiness.

## Troubleshooting

### `/topology` is not visible

- Confirm `SERVICERADAR_GOD_VIEW_ENABLED=true` for `web-ng`.
- Confirm the pod has restarted with updated env.

### Stream fails to join (`god_view_disabled`)

- Feature flag is disabled at runtime.
- Verify `web-ng` runtime env and effective config.

### Snapshot decode errors

- Check schema/version compatibility between server and client.
- Verify latest deployed frontend bundle matches backend snapshot contract.

### Frequent dropped snapshots

- Check snapshot budget configuration and host load.
- Reduce update pressure and verify telemetry around build time and drop counts.
