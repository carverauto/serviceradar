## ADDED Requirements

### Requirement: Independent recovery capacity

The system SHALL bound reconciliation, publication preparation and snapshot publication on separate queues independent of routine maintenance while preserving serialized publication and per-device exclusion.

#### Scenario: Comparisons saturate their queue

- **WHEN** comparisons remain backlogged and a device refresh and publication are due
- **THEN** both can complete without waiting for the comparison backlog to drain
- **AND** concurrent replicas cannot publish competing generations

#### Scenario: Publisher drain outlasts deferral on one replica

- **WHEN** a single replica's publisher drain repeatedly encounters many scopes still awaiting preparation for longer than the deferral interval
- **THEN** queued preparation completes without waiting for the drain to exit
- **AND** each prepared scope is eventually published

#### Scenario: Rolling queue transition

- **WHEN** older writers enqueue work during queue adoption or rollback
- **THEN** a repeatable handoff preserves all pending work including scheduled retries without rewriting executing jobs
- **AND** consumers remain available until the old queue has no stranded work

### Requirement: Durable snapshot waits

The system SHALL preserve a matching device blocked solely by snapshot recovery without repeatedly comparing unchanged warehouse data on a short timer.

#### Scenario: Recovery stays blocked

- **WHEN** the digest matches but snapshot recovery remains pending
- **THEN** the worker durably records a wait and any required publication demand before releasing the job
- **AND** readiness stays unconfirmed and outstanding repair obligations remain intact

#### Scenario: Recovery advances after a restart

- **WHEN** a prerequisite changes while a wake notification is missed
- **THEN** a bounded sweep eventually schedules reassessment even behind unchanged waits
- **AND** the worker verifies current inputs before marking the device ready
- **AND** failure or a conflicting job cannot lose the obligation
