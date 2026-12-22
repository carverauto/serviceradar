## ADDED Requirements

### Requirement: Observation times for a resolved resource

The scoped JSON resource projection SHALL report `identity_observations`
for resolved identities using the same authorized observations as the
binding. Its earliest timestamp SHALL equal `identity_observed_at`. The
projection SHALL preserve existing resolution, access, pagination, query
budgets and timestamp precision.

#### Scenario: Direct device

- **WHEN** an authorized row resolves directly to a device
- **THEN** the object contains only `subject_last_seen_at` from that device
- **AND** a different availability change time is not used as device contact time

#### Scenario: Peer placement with a refreshed anchor

- **WHEN** a guest resolves through a cluster and the initial host observation predates the member refresh
- **THEN** `host_inventory_at` is the earliest observation across the initial host and verified members
- **AND** `guest_inventory_at`, `collection_target_last_seen_at` and `subject_last_seen_at` retain the guest record, collector contact and guest contact times respectively

#### Scenario: Standalone guest with unknown runtime

- **WHEN** placement resolves on a standalone host and runtime cannot be classified
- **THEN** the host and guest observations are included independently of runtime
- **AND** no runtime or reachability value is inferred from those timestamps

#### Scenario: No resolved subject

- **WHEN** identity is ambiguous, stale, unresolved or incomplete
- **THEN** the projection omits the breakdown even if a collector or originating alert is visible
- **AND** the response exposes no timing for candidate devices

#### Scenario: Bounded and authorized delivery

- **WHEN** a scoped page is read through the JSON API or execute_srql
- **THEN** the same authorized breakdown is available without further reads or exceeding the existing serialized context budget
- **AND** plain rows remain unchanged and continued reads recheck permissions
