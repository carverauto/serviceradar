## ADDED Requirements

### Requirement: Consistent resource context on observation details
Log, event and alert detail views SHALL use scoped SRQL resource context for supported resource links and related checks, keeping current observations distinct from historical facts.

#### Scenario: Guest moved after an event
- **WHEN** a guest is currently on a peer host
- **THEN** the view labels the collection target and current guest and host separately with the check time
- **AND** the guest link uses the verified subject UID without claiming historical ownership

#### Scenario: Alert has an originating event
- **WHEN** the authorized event ID exactly matches an alert reference
- **THEN** the view distinguishes that direct relationship from other same-device alerts
- **AND** neither constitutes proof of cause or impact

#### Scenario: Source only
- **WHEN** the user lacks inventory access or the deployment lacks projection support
- **THEN** the original authorized detail remains usable without a guest lookup or privileged fallback
