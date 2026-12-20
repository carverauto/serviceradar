## ADDED Requirements

### Requirement: Opt-in resource projection
SRQL SHALL support `context:resource` on scoped JSON log, event and alert row queries, preserving source fields, cardinality, sort order and pagination at the effective limit.

#### Scenario: Virtualization joins do not multiply observations
- **WHEN** two events reference the same device with many related observations
- **THEN** each source row receives its own versioned resource_context object
- **AND** following its page cursor yields the same next source rows as the plain query at the same limit

#### Scenario: Unsupported query shapes
- **WHEN** the modifier is supplied to an aggregate, projection that removes source identity, unsupported entity, Arrow request or executor without scoped resolution
- **THEN** the request fails explicitly before execution
- **AND** a quoted literal containing the token does not enable enrichment

#### Scenario: Backend parity
- **WHEN** equivalent synthetic telemetry is queried in separate CNPG and StarRocks configurations
- **THEN** both produce equivalent normalized facts for the same inventory and check time using only the configured telemetry backend
- **AND** a source query without the modifier retains its response shape

### Requirement: Scoped resource identity
The platform SHALL distinguish collection target, current subject and resident host, using one scoped resolver and exposing subject evidence only for a unique authorized match.

#### Scenario: Direct resource
- **WHEN** a log, event or alert supplies an unambiguous structured subject UID and inventory confirms that active device
- **THEN** the subject is that device with direct binding provenance and observation timestamps

#### Scenario: Cluster collection through a peer
- **WHEN** a verified Proxmox target reports a guest on another member of the same cluster, controller and integration
- **AND** the guest number uniquely matches an authoritative guest of the requested type with a distinct active device
- **THEN** the result identifies the collection target, guest and resident host separately
- **AND** a guest with the same number in another cluster cannot contribute evidence

#### Scenario: Uncertain identity
- **WHEN** references conflict, a guest number is duplicated, or two guests claim the same device
- **THEN** the result is ambiguous and contains no subject or subject evidence
- **AND** a separately verified collection target can remain visible

#### Scenario: Missing or expired membership
- **WHEN** a required identity observation expires or the membership read cannot finish
- **THEN** the result is stale or incomplete respectively and no host probe replaces guest evidence
- **AND** a complete independent standalone binding on the same page remains usable

#### Scenario: No reliable reference
- **WHEN** the only hint is a hostname, message text, address or provider-local number without its scope
- **THEN** the result is unresolved without speculative links

### Requirement: Authorization and bounded correlation
The scoped executor SHALL require source and device permissions, independently authorize each evidence family and enforce the page, read, byte and time limits in the design.

#### Scenario: Revoked access on continuation
- **WHEN** source or device access is lost before the next page
- **THEN** the enriched request is forbidden without returning saved context or consulting an elevated identity

#### Scenario: Optional family denied
- **WHEN** a caller can read the source and inventory but lacks alert access
- **THEN** no alert query runs and no derived alert identifiers, counts, presence hints or links are returned

#### Scenario: Originating alert links are independent of subject resolution
- **WHEN** an event row's ID exactly matches an alert whose device UID is null or differs from the subject, or the subject is unresolved
- **AND** the caller can request the event projection and read alerts
- **THEN** the alert is returned once under source_links with its own coverage, including at the same timestamp, from one batched lookup within the page budgets
- **AND** it is not counted as subject evidence or used to infer a device association or impact

#### Scenario: Probe ordering and coverage
- **WHEN** only a host changes reachability or the guest changes at or before the source time
- **THEN** none of those transitions appear as later guest evidence
- **AND** a complete empty check reports its interval and zero matches without asserting service health

#### Scenario: Uncertain or truncated evidence
- **WHEN** the time window is clipped, transition results conflict, or a reader hits a cap or fails
- **THEN** affected evidence reports partial or unavailable coverage and never implies a clean result
- **AND** independently completed evidence and source pagination survive

#### Scenario: Bounded batch
- **WHEN** the page contains repeated references and more evidence than the response budget
- **THEN** the executor deduplicates lookups within the page and returns bounded results with explicit coverage
- **AND** it never starts a separate lookup per source row
