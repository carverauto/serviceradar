## ADDED Requirements

### Requirement: Egress-Only Horizon Graph Projection
The Horizon topology projector SHALL write to the graph store only the external entities in the deployment's egress set, and SHALL acknowledge every other snapshot entity without a graph write.
The egress set contains:
- the upstream ASN of each egress interface;
- each Horizon prefix that covers a global address on an egress interface;
- the edges that connect them to this deployment's interfaces.

Eligibility SHALL be decided for each snapshot row against current interface
addresses and BMP sessions, not against what an earlier snapshot projected, so
that the result does not depend on shard order. The ASN anchor that a stitch
needs SHALL be created when the stitch is written. When an entity becomes
eligible after its snapshot row was processed, and Horizon provides the egress
status endpoint, the projector SHALL fetch that entity's current status from
Horizon.

Horizon probe sites (`Vantage`), traceroute hops, IXPs, facilities, anycast PoPs,
SaaS targets and AS-relationship edges are outside the egress set.

#### Scenario: Snapshot entity outside the egress set
- **WHEN** a Horizon snapshot shard contains an ASN that is not the upstream ASN of any egress interface
- **THEN** the shard is acknowledged
- **AND** no node or edge for that ASN is written

#### Scenario: Upstream ASN in the snapshot
- **WHEN** a snapshot shard contains the ASN that an egress interface is stitched to
- **THEN** that ASN node is written or refreshed with its Horizon attributes

#### Scenario: Prefix shard before ASN shard
- **WHEN** the shard carrying a prefix that covers an egress interface address arrives before any shard carrying that prefix's origin ASN
- **THEN** the prefix is written and attached to the interface
- **AND** the origin ASN anchor exists in the graph

#### Scenario: Entity becomes eligible between snapshots
- **WHEN** an egress interface gains a global address covered by a Horizon prefix after the latest snapshot was processed, and Horizon provides the egress status endpoint
- **THEN** the prefix is written with the status Horizon returns for it, without waiting for the next snapshot

#### Scenario: Graph size tracks egress interfaces
- **WHEN** Horizon snapshots grow from hundreds to thousands of ASNs while the egress interfaces are unchanged
- **THEN** the number of projected external nodes does not change

### Requirement: Egress Upstream ASN Precedence
The system SHALL stitch each egress interface to its upstream ASN using the first source that applies:
1. the operator's `egress_upstream_asn` setting on the interface;
2. the peer ASN of an eBGP session reported by BMP, in any current state, whose peer address falls in a subnet on the interface;
3. the origin ASN of the longest Horizon prefix that covers the interface's global address.

There SHALL be one stitched edge per interface and upstream ASN, aggregating every
BMP session to that ASN on that interface. Each stitched edge SHALL record its
source as `manual`, `bmp` or `prefix_origin`. An edge identified by BMP SHALL
remain while its sessions are down, and SHALL be removed only when the last
session record behind it is retired.

#### Scenario: Operator setting wins
- **WHEN** an interface has `egress_upstream_asn` set and an established BMP session to a different ASN
- **THEN** the interface is stitched to the configured ASN with source `manual`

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
- `down` when every live session behind the edge is down;
- `degraded` when some, but not all, live sessions behind the edge are down;
- `degraded` when all live sessions are established and the upstream has an active outage, or an egress prefix has RTBH or RPKI-invalid state;
- `degraded` when no live session is known and the upstream has an active outage;
- `healthy` when all live sessions are established and no adverse Horizon status applies;
- `unknown` otherwise.

A session is live while its router's BMP connection is up. The health value SHALL
carry the sources it was derived from.

#### Scenario: Session down
- **WHEN** the only live BMP session for an egress edge is down
- **THEN** the edge health is `down` regardless of Horizon status

#### Scenario: One of two sessions down
- **WHEN** an egress edge has two live BMP sessions and one of them is down
- **THEN** the edge health is `degraded`

#### Scenario: Established session, upstream outage
- **WHEN** the BMP session is established and Horizon reports an active outage for the upstream ASN
- **THEN** the edge health is `degraded`

#### Scenario: Router BMP connection lost
- **WHEN** the BMP connection of the router behind an egress edge is lost, and Horizon reports nothing adverse for the upstream ASN
- **THEN** the edge health is `unknown`, not `healthy`

#### Scenario: No BMP and no Horizon status
- **WHEN** no BMP session is known for the edge and Horizon reports nothing for the upstream ASN
- **THEN** the edge health is `unknown`, not `healthy`

### Requirement: Online Prune of Out-of-Set External Entities
The system SHALL remove external nodes, prefix records and edges outside the egress set, including interface attachments to out-of-set entities, with a throttled, recurring background sweep.
Each delete SHALL re-check egress-set membership at delete time and SHALL keep an
entity that is in the set at that moment. The sweep SHALL start only when every
core replica runs a version with the egress-only projector, and SHALL keep running
in later passes so that entities an older replica recreated are removed. The
sweep SHALL NOT block startup, stop ingestion, or make graph reads fail. It SHALL
persist its progress so that a restart resumes the current pass.

#### Scenario: Prune runs during ingestion
- **WHEN** the sweep is running and a Horizon snapshot arrives
- **THEN** the snapshot is projected normally
- **AND** Atlas egress reads continue to return results

#### Scenario: Entity becomes eligible during a pass
- **WHEN** the sweep has read a page containing a prefix, and before the delete an egress interface gains an address that the prefix covers
- **THEN** the prefix is not deleted

#### Scenario: Rolling upgrade
- **WHEN** at least one core replica still runs the previous version
- **THEN** the sweep does not start
- **AND** once all replicas run the new version, a later pass removes out-of-set entities written in the meantime

#### Scenario: Interrupted prune
- **WHEN** the node restarts while a sweep pass is in progress
- **THEN** the pass resumes from its stored watermark without re-scanning deleted ranges
