## ADDED Requirements

### Requirement: Atlas Internet Egress Health
The Atlas Internet egress layer SHALL render each egress edge as router, then egress interface, then upstream ASN, with one edge per interface and upstream ASN, and SHALL show the edge's health (`healthy`, `degraded`, `down` or `unknown`) and the sources of that health.
The layer SHALL NOT render Horizon probe sites, traceroute hops, IXPs, facilities,
anycast PoPs or SaaS targets.

#### Scenario: Upstream session down
- **WHEN** the only live BMP session behind an egress edge, or every live session behind it, goes down
- **THEN** the edge still renders, as `down`
- **AND** its tooltip shows the BMP session as the source, with the time of the last transition

#### Scenario: One of two sessions down
- **WHEN** an egress edge has two live BMP sessions and one of them goes down
- **THEN** the edge renders as `degraded`

#### Scenario: Health from Horizon only
- **WHEN** no BMP session is known for an egress edge and Horizon reports an active outage for its upstream ASN
- **THEN** the edge renders as `degraded`
- **AND** the tooltip states that no BGP session data is available

#### Scenario: No Internet graph beyond the upstream
- **WHEN** Atlas renders the egress layer
- **THEN** no node beyond the upstream ASN is drawn
