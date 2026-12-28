## ADDED Requirements

### Requirement: The trap stream never evicts accepted traps
Core SHALL be the only component that creates or reconciles the `SNMP_TRAPS` stream and its per-block consumers. The component that stores traps SHALL only bind to them and SHALL NOT create or change them. The stream SHALL have a finite `max_bytes`, SHALL refuse new messages when full, SHALL have no age limit, and SHALL free space when a message is stored. No rule that evicts the oldest messages SHALL apply to it. When the configured size is below the bytes stored, core SHALL leave the size unchanged and log both values.

#### Scenario: Enrolled leaf has an active trap collector
- **WHEN** Core finds no trap queue through the leaf JetStream domain
- **THEN** it creates a single-replica compact work queue with a finite byte limit, discard-new policy and no age limit
- **AND** the hub receives queued batches after the connection returns

#### Scenario: Full trap stream
- **GIVEN** the trap stream is at its size limit
- **WHEN** trapd publishes a batch
- **THEN** the publish is refused
- **AND** every accepted batch remains in the stream

#### Scenario: Smaller size configured
- **GIVEN** the trap stream stores 6 GiB with a limit of 10 GiB
- **WHEN** core starts with a configured size of 4 GiB
- **THEN** the limit stays at 10 GiB and the difference is logged

### Requirement: Trap and catalog storage is budgeted in every profile
The trap stream, the MIB operator layer object bucket and its pointer bucket SHALL each have a finite size in every JetStream profile, `compact` included. In `tenant-2g`, `compact` and `medium` these sizes SHALL be taken from the `events` reservation, and the documentation SHALL state that this shortens the `events` buffer there. The full shipped MIB catalog SHALL NOT be stored in NATS by default. A bucket for library updates between releases SHALL exist only in `small` and larger profiles, with its own budget entry, and in `medium` it SHALL also be taken from `events`. The documentation SHALL state how long the trap stream lasts at the full trap rate in each profile.

#### Scenario: Profile without free space
- **WHEN** the chart is rendered with `tenant-2g`, `compact` or `medium`
- **THEN** the trap stream, operator layer and pointer sizes, and in `medium` the library update bucket size, are taken from the `events` reservation and the render check passes

#### Scenario: Smallest profiles
- **WHEN** the chart is rendered with `tenant-2g` or `compact`
- **THEN** no library update bucket is created
