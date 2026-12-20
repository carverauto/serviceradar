## ADDED Requirements

### Requirement: Consistent resource context on observation details
Log, event and alert detail views SHALL use scoped SRQL resource context for supported resource links and related checks, keeping current observations distinct from historical facts.

#### Scenario: Guest moved after an event
- **WHEN** a guest is currently on a peer host
- **THEN** the view labels the collection target and current guest and host separately with the check time
- **AND** the guest link uses the verified subject UID without claiming historical ownership

#### Scenario: Alert has an originating event
- **WHEN** the event detail receives an authorized originating alert link from the projection
- **THEN** the view shows that alert as a source link separate from same-device alerts
- **AND** neither constitutes proof of cause or impact

#### Scenario: Originating alert without a device
- **WHEN** a caller with access to the event projection and alerts views an event whose originating alert has a null device UID
- **THEN** the alert appears as an originating source link with its own coverage, whether or not the subject resolved
- **AND** the view neither attributes the alert to the subject or collection target nor reports empty alert evidence as proof that no alert exists

#### Scenario: Source only
- **WHEN** the user lacks inventory access or the deployment lacks projection support
- **THEN** the original authorized detail remains usable without a guest lookup or privileged fallback
