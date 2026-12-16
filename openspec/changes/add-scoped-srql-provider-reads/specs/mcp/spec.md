## ADDED Requirements

### Requirement: Scoped provider reads through execute_srql
MCP SHALL serve optional case and recommendation reads only through the existing `execute_srql` tool and scoped SRQL discovery, using the same scoped executor, outcomes and cursors as JSON queries, accepting an optional `cursor` argument on `execute_srql` that is forwarded to the shared query path, and SHALL NOT add a case-specific tool.

#### Scenario: A case is looked up, listed or traced through history
- **WHEN** an authorized operator calls `execute_srql` with `in:cases case_id:"case-0001"`, a bounded list query or `in:cases history:true case_id:"case-0001" time:last_7d`
- **THEN** MCP returns the same visible rows, outcome and next cursor as the JSON path for the same scope
- **AND** an invisible case is indistinguishable from an absent one

#### Scenario: A continuation page is requested through MCP
- **WHEN** a client calls `execute_srql` with the same query and the `cursor` returned by the previous call
- **THEN** MCP returns the next page that the JSON path returns for that cursor and scope
- **AND** a call without `cursor` behaves exactly as `execute_srql` does today

#### Scenario: The tool list does not disclose the provider
- **WHEN** a client lists MCP tools with the provider disabled, enabled, or enabled but not permitted for the caller
- **THEN** the tool list is identical in all three cases
- **AND** only scoped discovery reveals whether the entities are available to that caller

#### Scenario: Recommendations require separate rights
- **WHEN** a caller can read cases but lacks recommendation permission
- **THEN** scoped discovery and case results disclose no recommendations
- **AND** `execute_srql` queries on `in:recommendations` are forbidden

#### Scenario: Results are untrusted
- **WHEN** provider prose describes an operation
- **THEN** MCP returns it as data without granting or invoking any mutation capability
