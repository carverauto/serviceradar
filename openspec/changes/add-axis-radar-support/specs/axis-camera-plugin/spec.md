## ADDED Requirements

### Requirement: AXIS radar identification
The AXIS plugin SHALL report `sensor_kind` for each device it inventories: `radar` when every image source of the device is a radar, otherwise `camera`. It SHALL omit the value when it cannot be determined, and SHALL NOT make the extra read on a device whose API discovery lists no radar API.

#### Scenario: Standalone radar
- **GIVEN** a device that lists a radar API and whose only image source has type `Radar`
- **WHEN** inventory runs
- **THEN** its descriptor carries `sensor_kind` `radar` with its model, serial and stream profiles

#### Scenario: Radar-video fusion camera
- **GIVEN** a device with one ordinary image source and one of type `Radar`
- **WHEN** inventory runs
- **THEN** its descriptor carries `sensor_kind` `camera`

#### Scenario: Kind cannot be read
- **GIVEN** a device that lists a radar API but refuses the image source read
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
