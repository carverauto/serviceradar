## ADDED Requirements

### Requirement: Horizon-Served Shared Fate and Customer Cone
The MCP `topology_blast_radius` modes `shared_fate_spofs` and `customer_cone` SHALL obtain their Internet-graph results from Horizon through the deployment's HorizonProxy, scoped to the deployment's upstream ASNs and egress prefixes, and SHALL map returned ASNs and prefixes to internal devices through the deployment's egress edges.
When Horizon is not configured, these modes SHALL return a `horizon_not_configured`
error. When the configured Horizon does not provide the endpoint, they SHALL
return `horizon_endpoint_unavailable`. They SHALL NOT return an empty result in
either case.

#### Scenario: Shared-fate query with Horizon configured
- **WHEN** an MCP client requests `shared_fate_spofs`
- **THEN** the request is sent to Horizon with the deployment's upstream ASNs and egress prefixes
- **AND** each returned single point of failure lists the internal devices whose egress depends on it

#### Scenario: Horizon not configured
- **WHEN** an MCP client requests `customer_cone` on a deployment without Horizon configured
- **THEN** the tool returns `horizon_not_configured`
- **AND** the tool does not return an empty cone

#### Scenario: Other modes stay local
- **WHEN** an MCP client requests `blast_radius` or `multi_hop_trace`
- **THEN** the query runs against the deployment's graph store
- **AND** it succeeds whether or not Horizon is configured
