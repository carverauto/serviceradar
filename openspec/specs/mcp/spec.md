# mcp Specification

## Purpose
Exposes ServiceRadar's read-only SRQL query engine, entity catalog, documentation resources, and inventory lookup tools over the Model Context Protocol (MCP) with OAuth bearer authentication, RBAC entity-access gating, rate limiting, and audit logging.
## Requirements
### Requirement: MCP tool parameters are quoted as SRQL literals
The MCP server MUST treat structured tool parameters that represent scalar string values (for example identifiers, names, and timestamps) as bound values when constructing SRQL queries, and MUST NOT concatenate raw parameter text into SRQL fragments.

#### Scenario: Device ID input cannot widen a query
- **GIVEN** a `devices.getDevice` request with `device_id` containing quotes and operators (for example `device' OR '1'='1`)
- **WHEN** the MCP server constructs the SRQL query
- **THEN** the query compares `device_id` to a single bound value representing the entire input value
- **AND** the query structure is not modified by the input (no additional boolean conditions are introduced)

#### Scenario: Gateway ID input cannot escape its filter
- **GIVEN** a request that filters by `gateway_id` via a structured parameter (not a raw SRQL filter string)
- **WHEN** the MCP server constructs the SRQL query
- **THEN** `gateway_id` is represented as a bound value and cannot terminate or extend the filter expression

### Requirement: MCP uses centralized parameter binding for scalar values
The MCP server MUST implement and use a single internal parameter binding mechanism for structured scalar values across all tools and shared query builders.

#### Scenario: Consistent quoting across tools
- **GIVEN** multiple MCP tools that include scalar string parameters in constructed SRQL queries
- **WHEN** each tool constructs its SRQL query
- **THEN** all scalar string parameters are bound using the same internal mechanism

### Requirement: Free-form SRQL is explicitly opt-in
Tools that accept free-form SRQL strings MUST explicitly label the parameter as raw SRQL input (for example `query` or `filter`) and MUST document that the value is passed through. Tools that accept structured scalar parameters MUST NOT interpret those parameters as SRQL fragments.

#### Scenario: Structured parameters are not treated as raw SRQL
- **GIVEN** a tool that accepts `device_id` or `gateway_id` as a structured parameter
- **WHEN** the parameter contains SRQL operators
- **THEN** the parameter is treated as a literal value, not parsed as SRQL syntax

### Requirement: MCP has regression tests for injection payloads
The MCP codebase MUST include tests that assert SRQL generated from structured tool parameters is safe against quote-based injection payloads.

#### Scenario: Regression tests detect unsafe interpolation
- **GIVEN** a known injection payload containing quotes and boolean operators
- **WHEN** the query builder is exercised in a test
- **THEN** the produced SRQL query binds the payload as a single parameter value
- **AND** the test fails if the payload alters the query structure

### Requirement: MCP exposes a device identity trace tool
The MCP server SHALL provide a `trace_device_identity` tool that accepts a device `uid`, `ip`, or `hostname` and returns, in one response: the current device record including tombstone fields, the canonical merge chain in both directions, revival audit events, identifier ownership with the currency projection, the identity evidence component with its cross-partition flag, the identity decisions naming the device, and the de-duplication tasks naming the device with their status. Non-uid seeds SHALL be resolved to a device uid through a bound device query that includes tombstoned devices. The tool SHALL be read-only and SHALL NOT expose merge, unmerge, delete, restore, or task resolution operations.

#### Scenario: Trace a tombstoned device to its survivor
- **GIVEN** device `sr:aaa` was merged into `sr:bbb` and subsequently tombstoned
- **WHEN** an operator calls `trace_device_identity` with `uid` `sr:aaa`
- **THEN** the response SHALL include the merge edge to `sr:bbb` with its reason, source, and timestamp
- **AND** the response SHALL include the tombstone `deleted_at`, `deleted_by`, and `deleted_reason`
- **AND** the operator SHALL NOT need to know the storage schema to obtain this

#### Scenario: Trace by hostname resolves the seed first
- **GIVEN** a tombstoned device whose hostname is `farm01`
- **WHEN** an operator calls `trace_device_identity` with `hostname` `farm01`
- **THEN** the tool SHALL resolve the hostname to a device uid through a bound device query that includes tombstoned devices
- **AND** the tool SHALL return the trace for that uid

#### Scenario: Identifier currency is reported in the trace
- **GIVEN** the traced device owns one MAC identifier matching its current facts and one that does not
- **WHEN** an operator calls `trace_device_identity`
- **THEN** the identifier section SHALL report `matches_current_facts` per identifier
- **AND** the operator SHALL be able to distinguish current corroborated ownership from a historical identifier

#### Scenario: Trace reports cross-partition evidence
- **GIVEN** the traced device is connected by shared identifier evidence to a device in another partition
- **WHEN** an operator calls `trace_device_identity`
- **THEN** the evidence section SHALL flag the cross-partition edge
- **AND** the evidence section SHALL distinguish direct evidence from transitive connectivity

#### Scenario: Trace reports why two devices were not merged
- **GIVEN** the merge policy refused to merge the traced device with another device, and the refusal opened a de-duplication task
- **WHEN** an operator calls `trace_device_identity`
- **THEN** the response SHALL include the identity decision with its kind and reason
- **AND** the response SHALL include the task and report it as open

### Requirement: MCP exposes a reconciliation run explanation tool
The MCP server SHALL provide an `explain_identity_reconciliation` tool that accepts a `run_id` or a time range and returns reconciliation run summaries including candidates, mergeable components, blocked components, largest blocked component, merges attempted, errors, the configured per-run cap, and whether the cap was reached. The tool SHALL return the device membership of blocked components, and on request the identity evidence edges for one named component. The tool SHALL be read-only.

#### Scenario: Explain why a run stopped early
- **GIVEN** the most recent reconciliation run performed merges equal to its configured cap
- **WHEN** an operator calls `explain_identity_reconciliation` for the last 24 hours
- **THEN** the response SHALL report the configured cap, the merges performed, and that the cap was reached

#### Scenario: Explain a blocked component
- **GIVEN** a run classified an ambiguous transitive component as blocked
- **WHEN** an operator calls `explain_identity_reconciliation` with that run and component
- **THEN** the response SHALL list the component device uids
- **AND** the response SHALL include the evidence edges distinguishing direct evidence from transitive connectivity

#### Scenario: A failed run is explained rather than absent
- **GIVEN** a reconciliation run raised and was rescued
- **WHEN** an operator calls `explain_identity_reconciliation` for the covering time range
- **THEN** the response SHALL include the failed run with its status and error summary

### Requirement: Identity diagnostic tools bind scalar parameters
The `trace_device_identity` and `explain_identity_reconciliation` tools SHALL treat `uid`, `ip`, `hostname`, `run_id`, and component identifiers as bound scalar values through the shared parameter binding mechanism, and SHALL NOT concatenate them into SRQL fragments.

#### Scenario: Injection payload in a uid cannot widen the trace
- **GIVEN** a `trace_device_identity` request whose `uid` contains quotes and boolean operators
- **WHEN** the server constructs its SRQL queries
- **THEN** the payload SHALL be bound as a single value
- **AND** the query structure SHALL be unchanged by the input

#### Scenario: Injection payload in a hostname cannot escape its filter
- **GIVEN** a `trace_device_identity` request whose `hostname` contains SRQL operators
- **WHEN** the server constructs the seed resolution query
- **THEN** the hostname SHALL be bound as a single value and SHALL NOT terminate or extend the filter expression

### Requirement: Identity diagnostic tools enforce the SRQL permission gate
The identity diagnostic tools SHALL execute through the same SRQL path as `execute_srql`, so that the `devices.view` entity permission gate and the projection redaction rules are applied once and cannot be bypassed by calling a tool instead of submitting a query.

#### Scenario: Caller without devices.view is refused by the tool
- **GIVEN** an authenticated MCP caller holding `settings.mcp.manage` but not `devices.view`
- **WHEN** that caller invokes `trace_device_identity`
- **THEN** the call SHALL be rejected as forbidden
- **AND** no identity diagnostic data SHALL be returned

#### Scenario: Redaction applies to tool output
- **GIVEN** a merge audit record whose `details` jsonb carries an unrecognized key
- **WHEN** that record is returned through `trace_device_identity`
- **THEN** the unrecognized key SHALL be absent from the tool response

### Requirement: Sweep diagnostics are discoverable through MCP

The MCP SRQL tools SHALL surface the sweep diagnostics entities through the
existing generic query and documentation tools, without adding sweep-specific
tools.

#### Scenario: Sweep entities appear in the catalog
- **GIVEN** an MCP client calling the SRQL catalog tool
- **WHEN** it requests a sweep diagnostics entity
- **THEN** the entity's fields, enums and control tokens SHALL be returned
- **AND** the entity SHALL appear in the generated entity list

#### Scenario: Sweep recipes are discoverable by task
- **GIVEN** an MCP client looking up SRQL documentation for sweeps
- **WHEN** it searches for sweep, scan or port coverage
- **THEN** recipes SHALL be returned for identifying which sweep groups target a
  device, counting per-agent sweep results, and identifying where sweep groups
  overlap or last wrote a device's availability

#### Scenario: No new MCP tools are introduced
- **GIVEN** the existing generic SRQL execute, catalog and lookup tools
- **WHEN** sweep diagnostics are exposed
- **THEN** they SHALL be reachable through those tools
- **AND** no sweep-specific MCP tool SHALL be added

#### Scenario: Documented retention prevents a false negative
- **GIVEN** an operator querying raw sweep results beyond their retention window
- **WHEN** the catalog documentation for the entity is read
- **THEN** the retention window SHALL be stated
- **AND** the operator SHALL be directed to the coverage rollup entity for older
  history, so an empty result is not mistaken for an absence of sweep activity

### Requirement: MCP sweep diagnostics respect authorization boundaries

Sweep diagnostics reached through MCP SHALL be subject to the same partition and
authorization boundaries as any other SRQL entity, and SHALL NOT expose
credential material.

#### Scenario: Sweep diagnostic entities require networks.sweeps.view in MCP
- **GIVEN** an MCP caller without `networks.sweeps.view` permission
- **WHEN** it calls `execute_srql` against any sweep diagnostic entity
- **THEN** the tool call SHALL return JSON-RPC 200 with `isError: true` and
  `"forbidden"`

#### Scenario: Sweep diagnostics carry no credentials
- **GIVEN** any sweep diagnostics entity reached through MCP
- **WHEN** results are returned
- **THEN** no community string, credential secret or compiled config document
  SHALL be present in the response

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
