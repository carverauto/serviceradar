# horizon-egress-topology Specification

## Purpose
Defines egress-only Horizon external topology projection into Dgraph, egress upstream ASN precedence and edge health computation from BMP sessions and Horizon status, and online membership-checked pruning of out-of-set external entities.
## Requirements
### Requirement: Egress-Only Horizon Graph Projection
The Horizon topology projector SHALL write to the graph store only the external entities in the deployment's egress set, and SHALL acknowledge every other snapshot entity without a graph write.
The egress set contains:
- the upstream ASNs of each egress interface, primary and secondary;
- the most specific Horizon prefix that covers each global address on an egress interface, and that prefix's origin ASNs;
- the edges that connect them to this deployment's interfaces.

The egress set SHALL be computed from current interface addresses, operator
settings and BMP sessions together with Horizon's egress status lookup by egress
address, which returns for each address the most specific covering prefix, its
origin ASNs, the prefix status and the ASN attributes, or `not_covered`. It SHALL
NOT depend on shard order or on what an earlier snapshot projected. The projector
SHALL write newly eligible entities with the attributes and status the lookup
returned, and SHALL use snapshot rows only to refresh entities already in the
set. The ASN anchor that a stitch needs SHALL be created when the stitch is
written. When the lookup fails, the projector SHALL keep its last successful
result and SHALL NOT widen the projection.

The egress-only projection SHALL NOT be enabled until every serving core and
web-ng replica reports a version whose MCP `shared_fate_spofs` and
`customer_cone` modes are served by Horizon.

Horizon probe sites (`Vantage`), traceroute hops, IXPs, facilities, anycast PoPs,
SaaS targets and AS-relationship edges are outside the egress set.

#### Scenario: Snapshot entity outside the egress set
- **WHEN** a Horizon snapshot shard contains an ASN that is neither an upstream ASN of any egress interface nor an origin ASN of an eligible egress prefix
- **THEN** the shard is acknowledged
- **AND** no node or edge for that ASN is written

#### Scenario: Upstream ASN in the snapshot
- **WHEN** a snapshot shard contains the ASN that an egress interface is stitched to
- **THEN** that ASN node is written or refreshed with its Horizon attributes

#### Scenario: Either shard order converges
- **WHEN** an egress interface with no operator setting and no BMP session has an address that Horizon covers with a prefix originated by ASN 64500, and the snapshot shard carrying ASN 64500 arrives before or after the shard carrying the prefix
- **THEN** in both orders the prefix is attached to the interface and `asn:64500` is written with the attributes and status from the egress status lookup

#### Scenario: Entity becomes eligible between snapshots
- **WHEN** an egress interface gains a global address after the latest snapshot was processed, and the egress status lookup returns a covering prefix for it
- **THEN** that prefix and its origin ASNs are written with the status and attributes the lookup returned, without waiting for the next snapshot

#### Scenario: Address not covered
- **WHEN** the egress status lookup returns `not_covered` for an egress address
- **THEN** no prefix is written for that address

#### Scenario: Graph size tracks egress interfaces
- **WHEN** Horizon snapshots grow from hundreds to thousands of ASNs while the egress interfaces are unchanged
- **THEN** the number of projected external nodes does not change

### Requirement: Egress Upstream ASN Precedence
The system SHALL select each egress interface's primary upstream ASN using the first source that applies:
1. the operator's `egress_upstream_asn` setting on the interface;
2. the peer ASNs of eBGP sessions reported by BMP, in any current state, whose peer address falls in a subnet on the interface;
3. the origin ASN of the longest Horizon prefix that covers the interface's global address.

Edges from the selected source SHALL be flagged primary. When the operator
setting applies, BMP-observed sessions to other ASNs on the interface SHALL remain
as separate secondary edges with source `bmp`. A `prefix_origin` edge SHALL be
written only when neither the operator setting nor BMP applies. There SHALL be one
stitched edge per interface and upstream ASN, aggregating every BMP session to
that ASN on that interface. Each stitched edge SHALL record its source as
`manual`, `bmp` or `prefix_origin`. A BMP edge, primary or secondary, SHALL
remain while its sessions are down, and SHALL be removed only when the last
session record behind it is retired. Primary and secondary edges' ASNs SHALL
both be in the egress set.

#### Scenario: Operator setting wins
- **WHEN** an interface has `egress_upstream_asn` 64501 set and a BMP session to ASN 64500
- **THEN** the interface has a primary edge to `asn:64501` with source `manual`
- **AND** a secondary edge to `asn:64500` with source `bmp`
- **AND** neither ASN is pruned

#### Scenario: BMP session without Horizon prefix coverage
- **WHEN** an interface has no operator setting and no covering Horizon prefix, and has an established eBGP session to ASN 64500 whose peer address is in the interface subnet
- **THEN** the interface is stitched to `asn:64500` with source `bmp`

#### Scenario: Upstream session goes down
- **WHEN** the only BMP session behind an interface's edge to ASN 64500 goes down
- **THEN** the edge to `asn:64500` remains with source `bmp`
- **AND** its health is `down`

#### Scenario: Two sessions to one upstream ASN
- **WHEN** an interface has an IPv4 and an IPv6 eBGP session to ASN 64500
- **THEN** the interface has exactly one stitched edge to `asn:64500`

#### Scenario: Multiple upstream ASNs
- **WHEN** an interface has eBGP sessions to two different peer ASNs
- **THEN** the interface has one stitched edge per peer ASN

### Requirement: Egress Edge Health
The system SHALL compute each egress edge's health as `healthy`, `degraded`, `down` or `unknown`, from the live BMP sessions behind the edge and the Horizon status of the upstream ASN and the egress prefixes. The state is derived as follows:
- with no live session behind the edge (none known, or none live): `degraded` when the upstream has an active outage, otherwise `unknown`;
- with at least one live session, all down: `down`;
- with at least one live session down and at least one up: `degraded`;
- with at least one live session, all up: `degraded` when the upstream has an active outage or an egress prefix has RTBH or RPKI-invalid state, otherwise `healthy`.

A session is live while its router's current BMP connection is up and the
session has reported fresh evidence on that connection, either a replayed Peer Up
or a fresh transition. An event carrying an earlier connection's id is not
evidence. A session whose router disconnected, or whose router
opened a new connection on which the session has not yet reported, is not live. The health value SHALL
carry the sources it was derived from.

#### Scenario: Session down
- **WHEN** the only live BMP session for an egress edge is down
- **THEN** the edge health is `down` regardless of Horizon status

#### Scenario: One of two sessions down
- **WHEN** an egress edge has two live BMP sessions and one of them is down
- **THEN** the edge health is `degraded`

#### Scenario: Established session, upstream outage
- **WHEN** every live BMP session for an egress edge is established and Horizon reports an active outage for the upstream ASN
- **THEN** the edge health is `degraded`

#### Scenario: Router BMP connection lost
- **WHEN** the BMP connection of the router behind an egress edge is lost, and Horizon reports nothing adverse for the upstream ASN
- **THEN** the edge health is `unknown`, not `healthy`

#### Scenario: Reconnect without replay
- **WHEN** a router opens a new BMP connection, with or without a prior `disconnected`, and reports neither a replayed Peer Up nor a transition for a session that was `up` before, and Horizon reports nothing adverse
- **THEN** that session is not live
- **AND** an edge with no other live session has health `unknown`, not `healthy`

#### Scenario: No BMP and no Horizon status
- **WHEN** no BMP session is known for the edge and Horizon reports nothing for the upstream ASN
- **THEN** the edge health is `unknown`, not `healthy`

### Requirement: Online Prune of Out-of-Set External Entities
The system SHALL remove external nodes, prefix records and edges outside the egress set, including interface attachments to out-of-set entities, with a throttled, recurring background sweep.
Each delete SHALL re-check egress-set membership at delete time and SHALL keep an
entity that is in the set at that moment. The sweep SHALL follow the rollout gate
in [Egress-Only Horizon Graph Projection](#requirement-egress-only-horizon-graph-projection)
and SHALL start only when every core replica runs a version with the egress-only
projector. It SHALL defer any delete whose eligibility depends on an egress
status lookup until the lookup succeeds for the current inputs. It SHALL keep
running in later passes to remove entities an older replica recreated. The
sweep SHALL NOT block startup, stop ingestion, or make graph reads fail. It SHALL
persist its progress so that a restart resumes the current pass.

#### Scenario: Prune runs during ingestion
- **WHEN** the sweep is running and a Horizon snapshot arrives
- **THEN** the snapshot is projected normally
- **AND** Atlas egress reads continue to return results

#### Scenario: Entity becomes eligible during a pass
- **WHEN** the sweep has read a page containing a prefix, and before the delete an egress interface gains an address that the prefix covers
- **THEN** the prefix is not deleted

#### Scenario: Lookup fails after an egress change
- **WHEN** an egress interface gains an address covered by a prefix already in the graph, and the egress status lookup for the new inputs fails
- **THEN** the sweep does not delete that prefix or its attachments
- **AND** a later pass decides once the lookup succeeds for the current inputs

#### Scenario: MCP replica not yet switched
- **WHEN** any serving core or web-ng replica still runs a version whose shared-fate and customer-cone modes read the graph store
- **THEN** neither the egress-only filter nor the sweep is enabled

#### Scenario: Rolling upgrade
- **WHEN** at least one core replica still runs the previous version
- **THEN** the sweep does not start
- **AND** once all replicas run the new version, a later pass removes out-of-set entities written in the meantime

#### Scenario: Interrupted prune
- **WHEN** the node restarts while a sweep pass is in progress
- **THEN** the pass resumes from its stored watermark without re-scanning deleted ranges
