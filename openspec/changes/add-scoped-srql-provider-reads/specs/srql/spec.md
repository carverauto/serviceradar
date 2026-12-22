## ADDED Requirements

### Requirement: Optional provider read plans
SRQL SHALL compile cases and recommendations through its existing parser into bounded typed read plans for a deployment-configured adapter.

#### Scenario: A supported read is translated
- **WHEN** a caller requests `in:recommendations action:review time:last_24h limit:10` with those capabilities enabled
- **THEN** the plan contains typed filters, the canonical time specification, a resolved interval and bounded ordering
- **AND** neither JSON nor Arrow execution sends SQL or raw query text to the adapter

#### Scenario: An invalid plan cannot reach an executor
- **WHEN** a request includes an unknown field, a filter on `sources:` or `source_revision:`, `source_kind:` or `source_id:` without a declared `sources` field, an arbitrary destination, an unsupported aggregate, an ambiguous entity or an oversized window
- **THEN** the host rejects it without executing any backend

#### Scenario: An optional service is absent
- **WHEN** an authorized client requests a disabled entity or an enabled provider fails
- **THEN** the host distinguishes disabled and unavailable from a successful empty result
- **AND** no local SQL or fleet fallback occurs

#### Scenario: A capability declaration omits a mandatory field
- **WHEN** a provider enables an entity without declaring id, case_id, revision and updated_at
- **THEN** the host rejects the declaration and reports the provider as unavailable
- **AND** discovery offers neither entity from that provider

#### Scenario: Recommendation evidence is requested
- **WHEN** an authorized caller reads a recommendation whose provider supplies basis, follow-up, sources, coverage, verdict, reasons, shadow and model version
- **THEN** each field is returned as bounded typed data, with sources as at most 32 entries of source kind, source ID and source revision
- **AND** a response exceeding a list or text bound fails as invalid

### Requirement: Latest and history read modes
SRQL SHALL return the latest revision of each provider record by default and SHALL return retained revisions only when `history:true` is supplied with exactly one exact `case_id` on `in:cases` or `in:recommendations`.

#### Scenario: Latest is requested
- **WHEN** a caller requests `in:cases case_id:"case-0001"`
- **THEN** at most the highest revision of each matching record is returned
- **AND** if that revision is withheld the record is absent rather than replaced by an older revision

#### Scenario: History is requested
- **WHEN** a caller requests `in:recommendations history:true case_id:"case-0001" time:last_7d`
- **THEN** every retained, authorized revision updated in that window is returned in page order
- **AND** each revision is authorized against all of its own sources on every page

#### Scenario: One revision is requested
- **WHEN** a caller adds `revision:3` and an explicit `time:` window to a history query on `in:cases`, or also an exact `id:` on `in:recommendations`
- **THEN** at most that one revision is returned when it is retained, visible and updated within the window

#### Scenario: History is malformed or unsupported
- **WHEN** `history:true` lacks exactly one exact `case_id`, includes an aggregate, uses another token value, or targets a provider without history support
- **THEN** the host rejects it before contacting the adapter
- **AND** `revision:` without `history:true` is rejected

#### Scenario: A case is absent or expired
- **WHEN** the requested case or revision is unknown, invisible or past provider retention
- **THEN** the result is the same successful empty result in each case

### Requirement: Scoped visibility of provider results
The host and adapter SHALL require an authenticated current scope, entity rights, enabled capability and current access to every contributing source before returning any provider data.

#### Scenario: A mixed-source record is partially visible
- **WHEN** one contributing source is inaccessible or its authorization is unknown
- **THEN** the entire record revision is absent from rows, details, counts, links and pagination metadata

#### Scenario: A scope is missing or revoked
- **WHEN** a caller lacks the required scope or loses the entity grant between pages
- **THEN** the read is forbidden even with a previously valid cursor

#### Scenario: A provider returns an invalid response
- **WHEN** a provider returns an unrecognized field, invalid scalar type or excessive response
- **THEN** both JSON and Arrow fail without returning partial data or provider diagnostics

### Requirement: Stable provider pagination and discovery
SRQL SHALL expose only permitted capabilities in scoped discovery and provide deterministic bounded pages using host-signed cursors that freeze the first page's resolved interval, while rust/srql neither decodes nor mints offset or keyset cursors for provider plans.

#### Scenario: Records share an update time
- **WHEN** a caller follows a valid cursor across equal timestamps in a stable snapshot
- **THEN** record identity and revision break ties without omissions or duplicates

#### Scenario: A relative window is paged after the clock advances
- **WHEN** a caller resends `in:cases status:open time:last_24h` or a query using the default window with the page 1 cursor after time has passed
- **THEN** the cursor is accepted because the canonical time specification is unchanged
- **AND** page 2 uses the interval frozen in the cursor, not a newly resolved one

#### Scenario: A cursor no longer matches
- **WHEN** the scope, entity, read mode, filters, time specification, ordering or snapshot changes, or the cursor is tampered with
- **THEN** the cursor is rejected as incompatible
- **AND** a cursor past its expiry is rejected as expired

#### Scenario: Page size changes between pages
- **WHEN** a caller follows a valid cursor with a different `limit` than the previous page
- **THEN** the cursor is accepted and the next page continues after the last returned row with the new page size

#### Scenario: A previous page is requested
- **WHEN** a provider request carries `direction: "prev"`
- **THEN** the host rejects it before contacting the adapter

#### Scenario: Existing cursors are unaffected
- **WHEN** a caller pages any existing SQL, graph or fleet entity
- **THEN** rust/srql decodes and mints its cursors exactly as before

#### Scenario: A provider supports a subset
- **WHEN** only one entity and some optional fields or modes are enabled and authorized
- **THEN** the catalog and builder offer only that subset and reject unsupported filters and history requests
