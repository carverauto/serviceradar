## ADDED Requirements

### Requirement: Optical Transceivers, Hardware Sensors, Entities, and Resources SRQL Entities
SRQL SHALL expose `in:transceivers`, `in:device_sensors`, `in:device_hardware_entities`, and `in:device_hardware_resources` entities projecting device identity, operational status, numeric readings, thresholds, and hardware metadata, and SHALL register all four entities in the SRQL catalog for operator queries and Dashboard SDK frames.

#### Scenario: Query all transceivers within 3 dB of RX threshold
- **GIVEN** populated `platform.device_transceivers` records across a switch fleet
- **WHEN** a client executes `in:transceivers health:(alert,warning) sort:rx_margin_db:asc`
- **THEN** SRQL returns matching transceivers ordered by lowest optical margin with `device_uid`, `if_name`, `part_number`, `form_factor`, `rx_power_dbm`, `tx_power_dbm`, and `health`
