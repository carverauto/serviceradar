## ADDED Requirements

### Requirement: AXIS radar identification
The AXIS plugin SHALL report `sensor_kind` for each device it inventories: `radar` when the device's product type is `Security Radar`, ignoring case, and `camera` for any other product type. It SHALL omit the value when the device reports no product type, and SHALL NOT make an extra request to find it.

#### Scenario: Standalone radar
- **GIVEN** a device that reports product type `Security Radar`
- **WHEN** inventory runs
- **THEN** its descriptor carries `sensor_kind` `radar` with its model, serial and stream profiles

#### Scenario: Camera
- **GIVEN** a device that reports product type `Network Camera`
- **WHEN** inventory runs
- **THEN** its descriptor carries `sensor_kind` `camera`

#### Scenario: Kind cannot be read
- **GIVEN** a device that reports no product type
- **WHEN** inventory runs
- **THEN** the descriptor omits `sensor_kind`
- **AND** the rest of the inventory is still reported

### Requirement: AXIS radar events
Radar alarm and radar fault events SHALL be stored through the AXIS event path. An MQTT event whose `message.source` is absent SHALL be accepted with an empty source. A radar fault SHALL be rated High only while its `disruption` value is active.

#### Scenario: Alarm without a source
- **WHEN** a radar publishes an alarm event with `active` set and no `message.source`
- **THEN** one event is stored for the radar's device with the topic and the value

#### Scenario: Fault clears
- **WHEN** a radar publishes its fault event with `disruption` false
- **THEN** the stored event is Informational

#### Scenario: Malformed source
- **WHEN** an event carries a `message.source` that is not an object
- **THEN** the event is refused and counted as dropped

#### Scenario: WebSocket polling of a radar
- **GIVEN** a radar polled over WebSocket with no topic filter configured
- **WHEN** events are collected
- **THEN** the plugin asks only for radar alarm and radar fault topics

### Requirement: Live events without outgoing device traffic
The system SHALL offer an AXIS event mode in which the agent keeps an event connection open to the device, so that events arrive without the device connecting out. The mode SHALL be off unless selected. On its first connection it SHALL send only active states, and after a reconnect only states that changed. It SHALL reconnect after a loss, and SHALL report a device whose connection is not established.

#### Scenario: Short alarm
- **GIVEN** a radar that cannot reach a broker, with the listening mode selected
- **WHEN** an alarm starts and ends within 2 seconds
- **THEN** both changes are stored for the radar's device

#### Scenario: An event does not wait for the next poll
- **GIVEN** a connected radar and a gateway that can be reached
- **WHEN** an alarm starts
- **THEN** the agent sends it without waiting for its next delivery poll
- **AND** the server writes it to the telemetry store without waiting for the load interval of bulk telemetry

#### Scenario: Reconnect
- **GIVEN** a connection that was lost and restored while no state changed
- **WHEN** the device replays its current states
- **THEN** no new alarm is stored

#### Scenario: Login refused
- **WHEN** the device refuses the event login
- **THEN** the device's event collection is reported as failing
- **AND** its inventory and live view keep working
