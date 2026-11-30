## ADDED Requirements

### Requirement: Egress-Only Horizon Graph Projection
The Horizon topology projector SHALL write to the graph store only the external entities in the deployment's egress set, and SHALL acknowledge every other snapshot entity without a graph write.
The egress set contains:
- the upstream ASN of each egress interface;
- each Horizon prefix that covers a global address on an egress interface;
- the edges that connect them to this deployment's interfaces.

Horizon probe sites (`Vantage`), traceroute hops, IXPs, facilities, anycast PoPs,
SaaS targets and AS-relationship edges are outside the egress set.

#### Scenario: Snapshot entity outside the egress set
- **WHEN** a Horizon snapshot shard contains an ASN that is not the upstream ASN of any egress interface
- **THEN** the shard is acknowledged
- **AND** no node or edge for that ASN is written

#### Scenario: Upstream ASN in the snapshot
- **WHEN** a snapshot shard contains the ASN that an egress interface is stitched to
- **THEN** that ASN node is written or refreshed with its Horizon attributes

#### Scenario: Graph size tracks egress interfaces
- **WHEN** Horizon snapshots grow from hundreds to thousands of ASNs while the egress interfaces are unchanged
- **THEN** the number of projected external nodes does not change

### Requirement: Egress Upstream ASN Precedence
The system SHALL stitch each egress interface to its upstream ASN using the first source that applies:
1. the operator's `egress_upstream_asn` setting on the interface;
2. the peer ASN of an established eBGP session whose peer address falls in a subnet on the interface;
3. the origin ASN of the longest Horizon prefix that covers the interface's global address.

Each stitched edge SHALL record its source as `manual`, `bmp` or `prefix_origin`.

#### Scenario: Operator setting wins
- **WHEN** an interface has `egress_upstream_asn` set and an established BMP session to a different ASN
- **THEN** the interface is stitched to the configured ASN with source `manual`

#### Scenario: BMP session without Horizon prefix coverage
- **WHEN** an interface has no operator setting and no covering Horizon prefix, and has an established eBGP session to ASN 64500 whose peer address is in the interface subnet
- **THEN** the interface is stitched to `asn:64500` with source `bmp`

#### Scenario: Multiple upstream sessions
- **WHEN** an interface has established eBGP sessions to two different peer ASNs
- **THEN** the interface has one stitched edge per peer ASN

### Requirement: Egress Edge Health
The system SHALL compute each egress edge's health as `healthy`, `degraded`, `down` or `unknown`, from the BMP session state and the Horizon status of the upstream ASN and the egress prefixes. The state is derived as follows:
- `down` when the session is down;
- `degraded` when an established session coexists with an active upstream outage, or with RTBH or RPKI-invalid state on an egress prefix;
- `degraded` when no session is known and the upstream has an active outage;
- `healthy` when the session is established and no adverse Horizon status applies;
- `unknown` otherwise.

The health value SHALL carry the sources it was derived from.

#### Scenario: Session down
- **WHEN** the BMP session for an egress edge is down
- **THEN** the edge health is `down` regardless of Horizon status

#### Scenario: Established session, upstream outage
- **WHEN** the BMP session is established and Horizon reports an active outage for the upstream ASN
- **THEN** the edge health is `degraded`

#### Scenario: No BMP and no Horizon status
- **WHEN** no BMP session is known for the edge and Horizon reports nothing for the upstream ASN
- **THEN** the edge health is `unknown`, not `healthy`

### Requirement: Online Prune of Out-of-Set External Entities
On upgrade, the system SHALL remove external nodes and edges outside the egress set using a throttled, resumable background job.
The job SHALL NOT block startup, stop ingestion, or make graph reads fail. It
SHALL persist its progress so that a restart resumes where it stopped. On an
installation with no out-of-set entities, it SHALL do nothing.

#### Scenario: Prune runs during ingestion
- **WHEN** the prune job is running and a Horizon snapshot arrives
- **THEN** the snapshot is projected normally
- **AND** Atlas egress reads continue to return results

#### Scenario: Interrupted prune
- **WHEN** the node restarts while the prune job is in progress
- **THEN** the job resumes from its stored watermark without re-scanning deleted ranges
