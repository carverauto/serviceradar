## ADDED Requirements

### Requirement: Optical Transceivers, Hardware Sensors, Entities, and Resources SRQL Entities
SRQL SHALL register `in:transceivers`, `in:device_sensors`, `in:device_hardware_entities` and `in:device_hardware_resources` in the catalog for queries and Dashboard SDK frames with numeric comparisons, device identity, status, readings, thresholds and hardware metadata. Optics MUST expose `health` (ok, warning, alert, no_readings), `rx_margin_db`, `tx_margin_db` and independent directional <3 dB flags.

#### Scenario: Query all transceivers within 3 dB of RX threshold
- **GIVEN** `platform.device_transceivers` containing optic `A` (`health: "alert"`, `rx_margin_db: -2.0`), optic `B` (`health: "ok"`, `rx_margin_db: 2.0`, independent low-margin flag set), and optic `C` (`health: "alert"` due to TX alarm only, `rx_margin_db: 8.0`)
- **WHEN** a client executes `in:transceivers rx_margin_db:<=3 sort:rx_margin_db:asc`
- **THEN** SRQL returns optics `A` (`health: "alert"`) and `B` (`health: "ok"`) ordered by lowest `rx_margin_db` with `device_uid`, `if_name`, `part_number`, `form_factor`, `rx_power_dbm`, `tx_power_dbm`, `rx_margin_db`, `tx_margin_db`, directional margin flags, and `health`
- **AND** TX-only alarm optic `C` (`rx_margin_db: 8.0`) is excluded
