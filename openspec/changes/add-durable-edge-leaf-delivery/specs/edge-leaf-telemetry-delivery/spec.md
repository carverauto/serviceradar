## ADDED Requirements

### Requirement: Telemetry stored on a leaf reaches ServiceRadar
The system SHALL store every telemetry message that a managed edge leaf's streams accepted, including messages accepted while the leaf had no connection to the hub, unless the leaf's own stream limits deleted the message first.
It SHALL read them from the leaf's streams through durable consumers on the leaf, and SHALL acknowledge a message only after its rows are stored. It SHALL need no operator action after an outage.

#### Scenario: Message received during an outage
- **GIVEN** a managed leaf with no connection to the hub
- **WHEN** its syslog collector receives a message, and the connection later returns
- **THEN** the message SHALL be stored in ServiceRadar with its original timestamp

#### Scenario: Hub restarts during the outage
- **GIVEN** a leaf that stored messages while it was disconnected
- **WHEN** the hub restarts before the leaf reconnects
- **THEN** every stored message SHALL be read after the reconnect
- **AND** no message SHALL create a second row

#### Scenario: Telemetry store is unavailable
- **GIVEN** a connected leaf
- **WHEN** the telemetry store is unavailable for longer than the acknowledgement wait
- **THEN** unstored messages SHALL remain on the leaf
- **AND** they SHALL be stored after the store recovers

#### Scenario: Leaf storage is replaced
- **WHEN** a leaf's JetStream storage is replaced and its streams start again at sequence 1
- **THEN** the durable consumers SHALL be created again without operator action
- **AND** every message in the new streams SHALL be stored

### Requirement: One delivery path per leaf
The system SHALL deliver a telemetry message from a leaf through exactly one path.
For a leaf whose streams are read by the hub, the hub SHALL refuse telemetry subjects that the leaf forwards live.

#### Scenario: Connected leaf
- **GIVEN** a leaf whose streams are read by the hub
- **WHEN** a collector publishes a message while the leaf is connected
- **THEN** the message SHALL be stored on the leaf and in no hub stream
- **AND** it SHALL create one row

#### Scenario: Unmanaged leaf
- **GIVEN** a leaf that is not managed
- **WHEN** core evaluates it
- **THEN** it SHALL NOT be switched
- **AND** its site SHALL be shown as not durable

### Requirement: Installed leaves are switched without loss
The system SHALL switch an installed managed leaf to stored delivery without a change on the leaf's host and without losing a message that the leaf holds.
Core SHALL create the durable consumers, starting at the first message the leaf still holds, before it changes the leaf's grant.

#### Scenario: Switch under load
- **GIVEN** an installed managed leaf that is receiving telemetry
- **WHEN** core switches it
- **THEN** every message received before, during and after the switch SHALL be stored

#### Scenario: Core stops during the switch
- **WHEN** core stops after changing the grant and before reading starts
- **THEN** the leaf SHALL keep storing telemetry
- **AND** core SHALL finish the switch after it restarts

### Requirement: A leaf holds only the grants it needs
The hub SHALL grant a managed leaf an explicit list of subjects for its own site and SHALL NOT grant it `>`.
The list SHALL contain the subjects needed to read its streams and the subjects its site forwards that no leaf stream stores.

#### Scenario: Leaf client publishes telemetry to the hub
- **GIVEN** a leaf that has been switched
- **WHEN** a client on the leaf publishes on a subject of a hub stream
- **THEN** the hub stream SHALL NOT store the message

#### Scenario: Leaf client targets another leaf
- **WHEN** a client on one leaf sends a request to another leaf's JetStream API, or publishes to its reader's inbox
- **THEN** the request SHALL NOT be delivered

#### Scenario: Leaf supplies a foreign acknowledgement subject
- **WHEN** a pulled message carries a reply subject outside the reader's own durable consumer
- **THEN** the reader SHALL NOT store the message or publish to that subject
- **AND** the message SHALL be counted as refused

### Requirement: Leaf messages have a distinct identity
The system SHALL derive the identity of a leaf message without a message ID from the leaf's domain, the stream's creation time, the stream name and the sequence.

#### Scenario: Two leaves with the same sequence
- **GIVEN** two leaves whose `events` streams each hold a message at sequence 100 without a message ID
- **WHEN** both are stored
- **THEN** two rows SHALL exist

#### Scenario: Redelivered message
- **WHEN** a leaf message is delivered again after a lost acknowledgement
- **THEN** it SHALL map to the row it already created

### Requirement: Leaf streams have bounded retention for outages
Every telemetry stream created on a leaf SHALL have a positive size limit. A collector SHALL set or reconcile a size or age limit on a leaf stream only when that limit is configured for it, and every collector of an edge site SHALL be configured with the same limits for a shared stream.
Generated collector configuration for an edge site SHALL give every collector the packaged size limits, and SHALL keep `events` and `flows` messages for 7 days within them.

#### Scenario: Site offline for a day
- **GIVEN** less telemetry than the size limits hold
- **WHEN** a site is disconnected for 24 hours
- **THEN** its log and flow messages SHALL still be on the leaf when it reconnects

### Requirement: Leaf delivery state is visible
The edge site page and its API SHALL show, for each leaf and beside the site's connection status, whether its streams are being read, how many messages are waiting, when a message was last read, and how many messages expired before they were read.
A state that cannot be read SHALL be shown as unknown or unreachable, never as healthy.

#### Scenario: Leaf is unreachable
- **WHEN** a leaf has not answered for 15 minutes
- **THEN** its site SHALL show since when it has been unreachable
- **AND** one event SHALL be raised for that outage

#### Scenario: Messages expired unread
- **GIVEN** a disconnected leaf whose stream limits deleted unread messages
- **WHEN** the leaf reconnects
- **THEN** the site SHALL show how many messages were lost
- **AND** one event SHALL be raised for that loss

#### Scenario: Messages read right after the reconnect
- **GIVEN** a leaf whose stream limits deleted unread messages while it was disconnected
- **WHEN** newer messages are read after the reconnect, before any status check
- **THEN** the site SHALL still show how many messages were lost
- **AND** one event SHALL be raised for that loss

#### Scenario: Messages aged out before the switch
- **GIVEN** a leaf whose streams deleted messages before it was switched
- **WHEN** it is switched
- **THEN** the site SHALL show zero messages lost

#### Scenario: Read messages expire
- **GIVEN** a site that only receives syslog, whose messages were all read
- **WHEN** those messages expire on the leaf
- **THEN** the site SHALL show zero messages lost

### Requirement: One leaf does not affect another
The system SHALL isolate each leaf's setup, reading, pull budget and retries, so that an unreachable leaf or a large backlog does not stop delivery from other leaves or from the hub's own streams.

#### Scenario: One leaf is unreachable
- **GIVEN** two leaves, one of them unreachable
- **WHEN** the other receives telemetry
- **THEN** its messages SHALL be stored without waiting for the unreachable leaf
