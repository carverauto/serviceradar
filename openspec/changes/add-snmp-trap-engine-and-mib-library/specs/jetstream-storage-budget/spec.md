## ADDED Requirements

### Requirement: The trap stream never evicts accepted traps
EventWriter SHALL be the only component that creates or reconciles the `SNMP_TRAPS` stream. The stream SHALL have a finite `max_bytes`, SHALL refuse new messages when full, SHALL have no age limit, and SHALL free space when a message is stored. The rule that evicts the oldest messages of an EventWriter-created stream SHALL NOT apply to it. When the configured size is below the bytes stored, EventWriter SHALL leave the size unchanged and log both values.

#### Scenario: Full trap stream
- **GIVEN** the trap stream is at its size limit
- **WHEN** trapd publishes a batch
- **THEN** the publish is refused
- **AND** every accepted batch remains in the stream

#### Scenario: Smaller size configured
- **GIVEN** the trap stream stores 6 GiB with a limit of 10 GiB
- **WHEN** EventWriter starts with a configured size of 4 GiB
- **THEN** the limit stays at 10 GiB and the difference is logged

### Requirement: Trap and catalog storage is budgeted in every profile
The trap stream, the MIB operator layer object bucket and its pointer bucket SHALL each have a finite size in every JetStream profile, `compact` included. In `tenant-2g`, `compact` and `medium` these sizes SHALL be taken from the `events` reservation, and the documentation SHALL state that this shortens the `events` buffer there. The full shipped MIB catalog SHALL NOT be stored in NATS by default. A bucket for library updates between releases SHALL exist only in `small` and larger profiles, with its own budget entry. The documentation SHALL state how long the trap stream lasts at the full trap rate in each profile.

#### Scenario: Profile without free space
- **WHEN** the chart is rendered with `tenant-2g`, `compact` or `medium`
- **THEN** the trap stream and operator layer sizes are taken from the `events` reservation and the render check passes

#### Scenario: Smallest profiles
- **WHEN** the chart is rendered with `tenant-2g` or `compact`
- **THEN** no library update bucket is created
