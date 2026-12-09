## ADDED Requirements

### Requirement: Horizon-Served Shared Fate and Customer Cone
Once the configured Horizon provides the egress shared-fate and customer-cone endpoints, the MCP `topology_blast_radius` modes `shared_fate_spofs` and `customer_cone` SHALL obtain their Internet-graph results from it through the deployment's HorizonProxy, and SHALL map returned ASNs and prefixes to internal devices through the deployment's egress edges.
The request scope SHALL be the deployment's upstream ASNs and egress prefixes,
sent only to the deployment's own configured Horizon and without a customer
target. The modes SHALL keep their existing inputs and bounds: `seed`, `max_hops`
(1..8, default 4, sent as Horizon `max_depth`), `limit` (1..200, default 50) and
`min_targets` (1..200, default 2). MCP SHALL keep its existing normalization:
out-of-range values are clamped to the maximum, and missing, nonpositive or
non-integer values take the default, before the forwarding boundary validates the
constructed request. No MCP request accepted before this change SHALL be
rejected because of these inputs. The MCP route and the HorizonProxy entries for
these endpoints SHALL require `observability.events.view`.

For the egress status, shared-fate and customer-cone endpoints, HorizonProxy
SHALL construct the ASN, prefix and address scope from the deployment's egress
data, SHALL reject a request that carries caller-supplied scope or
customer-target fields or a non-empty URL query string, and SHALL validate `seed`, `max_hops`, `limit` and
`min_targets` against the bounds above. This applies to MCP and HTTP proxy
callers alike.

The minimum supported Horizon version for these modes is the first release that
provides the egress status, shared-fate and customer-cone endpoints, and it SHALL
be documented. No runtime readiness gate is applied to the configured Horizon.

These modes SHALL keep their existing graph-store implementation until this
switch is deployed. The [projection and prune requirements](../horizon-egress-topology/spec.md)
define the rollout gate that preserves their graph inputs during the switch.

When Horizon is not configured, these modes SHALL return a `horizon_not_configured`
error. When the configured Horizon does not provide the endpoint, they SHALL
return `horizon_endpoint_unavailable`. They SHALL NOT return an empty result in
either case.

#### Scenario: Shared-fate query with Horizon configured
- **WHEN** a client with `observability.events.view` requests `shared_fate_spofs` with `min_targets` 3
- **THEN** the request is sent to the configured Horizon with the deployment's upstream ASNs, egress prefixes and `min_targets` 3
- **AND** each returned single point of failure lists the internal devices whose egress depends on it

#### Scenario: Customer cone keeps its inputs
- **WHEN** a client requests `customer_cone` with seed `asn:64500`, `max_hops` 3 and `limit` 20
- **THEN** Horizon is asked for the cone of ASN 64500 with depth 3 and limit 20

#### Scenario: Caller-supplied scope through the HTTP proxy
- **WHEN** a client with `observability.events.view` posts to the shared-fate endpoint through the Horizon proxy with its own list of ASNs or prefixes, or a customer target
- **THEN** the request is rejected
- **AND** nothing is sent to Horizon

#### Scenario: Out-of-range MCP input is clamped
- **WHEN** an MCP client requests `customer_cone` with seed `asn:64500` and `max_hops` 9
- **THEN** Horizon is asked for the cone of ASN 64500 with depth 8

#### Scenario: Out-of-bounds input through the HTTP proxy
- **WHEN** a client posts to the customer-cone endpoint through the Horizon proxy with `max_hops` 9
- **THEN** the request is rejected
- **AND** nothing is sent to Horizon

#### Scenario: Configured Horizon lacks the endpoint
- **WHEN** the configured Horizon is older than the documented minimum version and a client requests `shared_fate_spofs`
- **THEN** the tool returns `horizon_endpoint_unavailable`
- **AND** the tool does not return an empty result

#### Scenario: Missing permission
- **WHEN** a client without `observability.events.view` requests `shared_fate_spofs`
- **THEN** the request is denied
- **AND** nothing is sent to Horizon

#### Scenario: Horizon not configured
- **WHEN** an MCP client requests `customer_cone` on a deployment without Horizon configured
- **THEN** the tool returns `horizon_not_configured`
- **AND** the tool does not return an empty cone

#### Scenario: Other modes stay local
- **WHEN** an MCP client requests `blast_radius` or `multi_hop_trace`
- **THEN** the query runs against the deployment's graph store
- **AND** it succeeds whether or not Horizon is configured
