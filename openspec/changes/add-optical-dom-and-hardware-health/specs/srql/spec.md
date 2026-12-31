## ADDED Requirements

### Requirement: Optical Transceivers, Hardware Sensors, Entities, and Resources SRQL Entities
SRQL SHALL expose `in:transceivers`, `in:device_sensors`, `in:device_hardware_entities`, and `in:device_hardware_resources` entities projecting device identity, operational status (`health` strictly in `ok | warning | alert | no_readings` for transceivers), numeric readings, thresholds, directional optical margins (`rx_margin_db`, `tx_margin_db`), independent directional `<3 dB` margin flags, and hardware metadata with numeric comparison predicates, and SHALL register all four entities in the SRQL catalog for operator queries and Dashboard SDK frames.

#### Scenario: Query all transceivers within 3 dB of RX threshold
- **GIVEN** `platform.device_transceivers` containing optic `A` (`health: "alert"`, `rx_margin_db: -2.0`), optic `B` (`health: "ok"`, `rx_margin_db: 2.0`, independent low-margin flag set), and optic `C` (`health: "alert"` due to TX alarm only, `rx_margin_db: 8.0`)
- **WHEN** a client executes `in:transceivers rx_margin_db:<=3 sort:rx_margin_db:asc`
- **THEN** SRQL returns optics `A` (`health: "alert"`) and `B` (`health: "ok"`) ordered by lowest `rx_margin_db` with `device_uid`, `if_name`, `part_number`, `form_factor`, `rx_power_dbm`, `tx_power_dbm`, `rx_margin_db`, `tx_margin_db`, directional margin flags, and `health`
- **AND** TX-only alarm optic `C` (`rx_margin_db: 8.0`) is excluded
