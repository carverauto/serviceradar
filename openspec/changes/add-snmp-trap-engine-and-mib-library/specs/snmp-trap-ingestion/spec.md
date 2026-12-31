## ADDED Requirements

### Requirement: Trap capacity
With a stream and spool sized for the run, the trap engine SHALL receive, translate and durably queue 5 million traps per minute from at least 100,000 distinct sources for 30 minutes with at most 0.01% loss, and SHALL accept 250,000 traps per second for 60 seconds with at most 0.1% loss. Every trap that reached the socket and was lost SHALL be counted.

#### Scenario: Sustained peak
- **WHEN** a generator sends 83,334 sequence-numbered synthetic traps per second from 100,000 source addresses for 30 minutes
- **THEN** at least 99.99% of the traps that reached the receiver's network interface are queued
- **AND** each of the rest is reported by a counter
- **AND** the test records drops before the socket separately and fails if they exceed 0.1% of the traffic sent

#### Scenario: Storage is slower than intake
- **WHEN** traps arrive faster than the configured store can write them
- **THEN** the traps wait in the stream or the spool
- **AND** the UI shows the backlog and its age

### Requirement: Bulk trap storage
The component that stores traps SHALL store them in loads that combine many batches, bounded by rows, bytes and age, SHALL acknowledge a batch only after its rows are stored, SHALL derive row IDs from the message ID and the position in the batch and never from arrival, so a late or repeated batch is stored once under its own timestamps, and SHALL give traps their own share of concurrent loads. The sustained storage rate SHALL be measured and documented separately for StarRocks and CNPG installs.

#### Scenario: Peak is stored afterwards
- **WHEN** a 30-minute peak of 150 million traps has been queued on a StarRocks install of the documented size
- **THEN** every trap is stored once, within four hours of the end of the peak

#### Scenario: Other data during a trap storm
- **WHEN** traps use their whole share of concurrent loads
- **THEN** loads for other datasets continue

#### Scenario: Store outage
- **WHEN** the store is unavailable or overloaded for longer than five redelivery intervals
- **THEN** every queued trap is stored after it recovers

### Requirement: Receive workers keep source order
Each receive worker SHALL own its socket, receive buffers, open batches and per-source state without locks shared with another worker. Traps from one source address SHALL be published in the order they were received. The engine SHALL refuse to run more than one worker unless all traffic from one source address reaches the same worker. Decoding, translation and batching SHALL be state machines that perform no I/O.

#### Scenario: Link goes down and up
- **WHEN** a device sends linkDown and then linkUp from two different source ports
- **THEN** linkDown is published before linkUp

#### Scenario: Same logic on every backend
- **WHEN** the same datagrams are fed to the socket backend and the scripted test source
- **THEN** the published records are identical except for the receive time

#### Scenario: No allocation per trap
- **WHEN** a worker has completed start-up and handles valid v1 and v2c traps
- **THEN** a counting allocator observes no heap allocation per trap on the worker thread

### Requirement: Socket receive backend
The trap engine SHALL receive through the batched socket backend behind the shared receive trait. It SHALL need no privileges beyond the default container profile.

#### Scenario: Default installation
- **WHEN** the engine starts with a default container profile
- **THEN** it receives traps through the socket backend

#### Scenario: Empty datagram
- **WHEN** an empty UDP datagram arrives
- **THEN** it is counted as malformed and reception continues

### Requirement: Lossless trap decoding
The trap engine SHALL preserve the PDU type, SNMP version, trap identity, source address, receive time and every decoded varbind with its type and exact bytes, except the bytes of `snmpTrapCommunity`. SNMPv1 traps SHALL receive a trap OID by the RFC 3584 mapping and SHALL keep their original header fields.

#### Scenario: Generic SNMPv1 trap
- **WHEN** an SNMPv1 trap with generic code 2 arrives
- **THEN** the record's trap OID is `1.3.6.1.6.3.1.1.5.3` and its name is `linkDown`

#### Scenario: Binary octet string
- **WHEN** a varbind holds the bytes `02 00 5e 10 00 01` for an object with a MAC address display hint
- **THEN** the record shows `02:00:5e:10:00:01` and keeps the original bytes

#### Scenario: Malformed varbind
- **WHEN** the third of five varbinds cannot be decoded
- **THEN** the record is stored with the readable varbinds, the position of the varbind that failed and the number of bytes left, and is marked as partly decoded
- **AND** the undecoded bytes are not stored

#### Scenario: Largest datagram
- **WHEN** a trap of 65,507 bytes arrives
- **THEN** every varbind is decoded

### Requirement: Trap translation
The trap engine SHALL translate the trap OID and each varbind with the active MIB catalog before publishing, and SHALL keep the numeric OID and raw value beside the translation. An unknown OID SHALL be shown as its longest known named prefix plus the remaining numbers and SHALL be marked unresolved.

#### Scenario: Known trap
- **WHEN** a `linkDown` trap for interface index 7 arrives with `ifOperStatus` 2
- **THEN** the record names the trap `IF-MIB::linkDown` and the value `down`
- **AND** its message is readable without knowing any OID

#### Scenario: Unknown vendor object
- **WHEN** no loaded MIB defines the received OID below a registered enterprise number
- **THEN** the record shows the registered vendor name and the numeric remainder, and is marked unresolved

#### Scenario: Translation does not fit the message limit
- **WHEN** translating a very large trap would exceed the broker's message limit
- **THEN** the trap is published with its decoded fields and no translation, and is marked untranslated, so that it is translated when read
- **AND** no raw packet bytes are published

### Requirement: Trap severity
Every trap record SHALL carry a severity text and number. The source SHALL be, in order, the operator's value for that notification, the shipped value, and otherwise informational. The upgrade SHALL list enabled rules whose matches change because traps now have a severity.

#### Scenario: Operator sets a severity
- **WHEN** an operator sets `linkDown` to warning in the MIB browser
- **THEN** later linkDown traps are stored as warning and name the operator's value as the source

#### Scenario: Unmapped trap
- **WHEN** a trap has no severity in the catalog
- **THEN** its severity is informational and the record states that it is the default

### Requirement: Reliable publishing
The trap engine SHALL publish traps in batches, keep at most one unacknowledged batch per partition and block, and publish different blocks in parallel. It SHALL retry a failed batch with the same bytes and message ID, and write batches to a bounded local spool when the broker refuses or does not acknowledge them. A block with spooled batches SHALL publish those first, oldest first, and new batches of that block SHALL join the end of its spool while other blocks continue. A publish failure SHALL NOT end the process.

#### Scenario: Retried batch
- **GIVEN** batch B1 with a linkDown and a later batch B2 with a linkUp, from one source and so on one block
- **WHEN** the publish of B1 fails and is retried
- **THEN** B2 is not published before B1 is acknowledged
- **AND** batches of other blocks continue to be published

#### Scenario: Spool drains after an outage
- **GIVEN** a block has spooled batches when the broker returns
- **WHEN** new traps for that block arrive while the spool drains
- **THEN** the spooled batches are published oldest first and the new batches after them

#### Scenario: Broker outage
- **WHEN** the broker is unavailable for ten minutes at a rate the configured spool can hold, and then returns
- **THEN** the spool drains and each trap is stored once, even when a batch was already accepted before the outage

#### Scenario: Spool is full
- **WHEN** the spool reaches its limit during an outage
- **THEN** the engine counts each trap it cannot accept and raises a health event

#### Scenario: Planned restart
- **WHEN** the engine is asked to stop while batches are open
- **THEN** each batch is published or spooled before exit, or its traps are counted as lost

#### Scenario: Edge site loses its hub
- **WHEN** an edge site is disconnected from the hub for ten minutes
- **THEN** traps received meanwhile are spooled and are stored in core after it returns

### Requirement: Trusted trap subject
Hub and edge trap receivers SHALL publish only zstd-compressed OTLP protobuf
batches on `traps.snmp.v1.<partition>.b<block>`. The Rust telemetry writer
SHALL check the `otlp-normalized-v1` schema header, validate the three-digit
block in 000 through 127, decode the partition token, and store the record
without Zen. The delivered subject SHALL determine the partition. Neither
`Sr-Agent-Id` nor `Sr-Partition` SHALL override attribution. The broker SHALL
scope each deployed receiver to its partition. A leaf link SHALL deny raw
trap subjects and use the domain-scoped JetStream source instead.

#### Scenario: Another identity publishes
- **WHEN** any other NATS identity publishes on the trap subject, including one with a wildcard publish grant
- **THEN** the broker refuses it

#### Scenario: Another partition's subject
- **WHEN** a trap receiver publishes on another partition's trap subject
- **THEN** the broker refuses it

#### Scenario: Header names another partition
- **WHEN** a batch on partition A's trap subject carries `Sr-Partition` set to partition B
- **THEN** its rows are stored with partition A

#### Scenario: Partition name round trip
- **WHEN** a partition name containing characters that are not allowed in a subject token is encoded
- **THEN** it forms one subject token and decodes to the same name

#### Scenario: Schema header is missing
- **WHEN** a batch without a known schema header arrives on the trap subject
- **THEN** it is refused and counted, and no row is stored

#### Scenario: JSON input
- **WHEN** JSON arrives on a trap subject
- **THEN** no log or alert is stored from that message

### Requirement: Inform acknowledgement
The trap engine SHALL answer a valid inform only after its batch is stored in the hub's trap stream or synced to a spool on persistent storage. In normal operation it SHALL answer within 500 ms, and SHALL hand the batch to the spool when the broker has not acknowledged it by then. The answer SHALL NOT be larger than the request.

#### Scenario: Inform is stored
- **WHEN** a v2c inform is received and its batch is acknowledged by the hub
- **THEN** the sender receives a response with the same request ID

#### Scenario: Inform is not stored
- **WHEN** neither the hub nor a persistent spool accepts the batch
- **THEN** no response is sent, so the sender retries

#### Scenario: Retransmitted inform
- **WHEN** the same inform arrives again because the first answer was late or lost
- **THEN** one row is stored and the sender receives a response

### Requirement: SNMP secrets are not stored
The trap engine SHALL omit SNMP community strings in headers and varbinds.
Raw packets SHALL NOT be published, stored or logged. Readers SHALL hide
any sensitive values in stored records.
An upgrade SHALL enqueue a one-time, restartable maintenance job to permanently
redact stored SNMP communities and their identifiable copies in CNPG and in
StarRocks when enabled. It SHALL preserve unrelated data and report incomplete
work without logging sensitive values.

#### Scenario: Trap with a community
- **WHEN** a v2c trap is received
- **THEN** no stored log, event or alert contains its community string

#### Scenario: Forwarded community
- **WHEN** the receiver decodes a forwarded `snmpTrapCommunity.0` varbind
- **THEN** the batch omits its value and any byte representation

#### Scenario: Upgrade with historical traps
- **WHEN** all older Core nodes have left
- **THEN** the job processes bounded pages of logs, events, alerts, notification deliveries and action records, including copied text and grouping keys
- **AND** it reports clean completion only after a complete pass finds no remaining matches or unchecked rows

#### Scenario: Refused community and copies
- **WHEN** trap text identifies a refused SNMP community, including a truncated quoted value, or a record repeats identifiable trap text
- **THEN** readers and the job mask the sensitive part while preserving surrounding text
- **AND** overlapping community values leave no partial disclosure, even in recognizable truncated copies

#### Scenario: Notification deduplication
- **WHEN** a delivery key is reproducible from its alert and current or historical template
- **THEN** the job regenerates a stable key from the redacted alert
- **AND** for an unknown template it masks identifiable copies, including transformed text

#### Scenario: Unrelated or operational values
- **WHEN** an unrelated log, varbind or operator input contains the same word as a community
- **THEN** a word match alone never changes it, including BGP communities and inputs of pending actions

#### Scenario: Incomplete cleanup
- **WHEN** a statement times out or a row cannot be updated or verified
- **THEN** the job reduces the page size on timeout, retains the evidence needed to retry and continues other rows
- **AND** persistent failures and ambiguous or oversized values are counted as incomplete without indefinite retries

### Requirement: Trap reception is observable
The trap engine SHALL report received, kernel-dropped, truncated, malformed, unresolved, published, spooled and refused traps, and the requested and granted receive buffer size, through JetStream metrics. The UI SHALL show the address devices must send to and the last trap time of each source, computed from stored traps. The system SHALL raise one event when traps from all sources stop for a configured period, 24 hours by default.

#### Scenario: Collector address changes
- **WHEN** no trap arrives from any previously active source for the configured period
- **THEN** one event states the last trap time, the number of sources affected and the current collector address

#### Scenario: One quiet device
- **WHEN** a single source stops sending while others continue
- **THEN** no event is raised unless an operator enabled it for that device

#### Scenario: Small receive buffer
- **WHEN** the node grants a smaller receive buffer than requested
- **THEN** the status shows both sizes and a warning names the node setting

#### Scenario: Kernel drops
- **WHEN** the socket buffer overflows and no further datagram arrives
- **THEN** the drop counter still rises by the number of datagrams dropped

### Requirement: Traps are linked to devices
Core SHALL link a stored trap to the inventory device whose confirmed address, in the partition taken from the trap subject, is the trap's source address, directly or through a snapshot of confirmed device addresses that core publishes to the component that stores traps, and a promoted event SHALL carry that device. The default installation SHALL preserve the source address.

#### Scenario: Source is a managed device
- **WHEN** a trap arrives from the confirmed management address of an inventory device
- **THEN** the trap page links to that device

#### Scenario: Address is not unique
- **WHEN** the source address matches no device or more than one in the partition
- **THEN** the trap is stored without a device and the page shows the source address
