## ADDED Requirements

### Requirement: Read-only scoped provider tools
MCP SHALL use the shared SRQL execution and discovery rules for optional provider entities and a bounded typed case lookup.

#### Scenario: A case is requested by ID
- **WHEN** an authorized operator supplies one valid case identifier
- **THEN** the typed tool binds the identifier as a scalar and returns the same visible case as an equivalent execute_srql query
- **AND** an invisible case is indistinguishable from an absent one

#### Scenario: Input cannot alter query structure
- **WHEN** the case identifier contains extra query syntax or exceeds its bound
- **THEN** the tool rejects the argument before contacting the adapter

#### Scenario: Recommendations require separate rights
- **WHEN** a caller can read cases but lacks recommendation permission
- **THEN** scoped discovery and case lookup disclose no recommendations
- **AND** direct recommendation queries are forbidden

#### Scenario: Results are untrusted
- **WHEN** provider prose describes an operation
- **THEN** MCP returns it as data without granting or invoking any mutation capability
