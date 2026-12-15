## ADDED Requirements

### Requirement: Optional provider read plans
SRQL SHALL compile cases and recommendations through its existing parser into bounded typed read plans for a deployment-configured adapter.

#### Scenario: A supported read is translated
- **WHEN** a caller requests `in:recommendations action:review time:last_24h limit:10` with those capabilities enabled
- **THEN** the plan contains typed filters, a resolved interval and bounded ordering
- **AND** neither JSON nor Arrow execution sends SQL or raw query text to the adapter

#### Scenario: An invalid plan cannot reach an executor
- **WHEN** a request includes an unknown field, arbitrary destination, unsupported aggregate, ambiguous entity or oversized window
- **THEN** the host rejects it without executing any backend

#### Scenario: An optional service is absent
- **WHEN** an authorized client requests a disabled entity or an enabled provider fails
- **THEN** the host distinguishes disabled and unavailable from a successful empty result
- **AND** no local SQL or fleet fallback occurs

### Requirement: Scoped visibility of provider results
The host and adapter SHALL require an authenticated current scope, entity rights, enabled capability and current access to every contributing source before returning any provider data.

#### Scenario: A mixed-source record is partially visible
- **WHEN** one contributing source is inaccessible or its authorization is unknown
- **THEN** the entire record is absent from rows, details, counts, links and pagination metadata

#### Scenario: A scope is missing or revoked
- **WHEN** a caller lacks the required scope or loses the entity grant between pages
- **THEN** the read is forbidden even with a previously valid cursor

#### Scenario: A provider returns an invalid response
- **WHEN** a provider returns an unrecognized field, invalid scalar type or excessive response
- **THEN** both JSON and Arrow fail without returning partial data or provider diagnostics

### Requirement: Stable provider pagination and discovery
SRQL SHALL expose only permitted capabilities in scoped discovery and provide deterministic bounded pages of latest records by default.

#### Scenario: Records share an update time
- **WHEN** a caller follows a valid cursor across equal timestamps in a stable snapshot
- **THEN** record identity and revision break ties without omissions or duplicates
- **AND** changing the scope, query or snapshot invalidates the cursor

#### Scenario: A provider supports a subset
- **WHEN** only one entity and some fields are enabled and authorized
- **THEN** the catalog and builder offer only that subset and reject unsupported filters
