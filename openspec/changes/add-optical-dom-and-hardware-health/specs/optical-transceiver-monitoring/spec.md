## ADDED Requirements

### Requirement: Dual-Path Optical DOM Collection via gNMI and SNMP
The system SHALL collect optical transceiver Digital Optical Monitoring (DOM) inventory and telemetry from both gNMI (`openconfig-platform-transceiver`) and SNMP (`ENTITY-MIB`, `ENTITY-SENSOR-MIB`, and vendor DOM MIBs), publishing all optical time-series readings through NATS JetStream and `event_writer` to the active telemetry backend (StarRocks when enabled, CNPG otherwise).
Collectors MUST NOT write optical metrics directly to CNPG or StarRocks. Multi-lane transceivers (such as 4-lane QSFP28 or 8-lane QSFP-DD) MUST preserve per-lane optical readings and worst-lane alert evaluation.

#### Scenario: gNMI streams QSFP28 optical readings through JetStream
- **GIVEN** a switch advertising `openconfig-platform-transceiver` on port `Ethernet1/24` with a 4-lane QSFP28 optic
- **WHEN** `rust/gnmi-collector` receives optical power, bias current, and temperature updates
- **THEN** the readings are published to JetStream and persisted by `event_writer` with device, interface, and lane dimensions
- **AND** `platform.device_transceivers` reflects the latest per-lane readings and worst-lane health status

### Requirement: Optical Margin Evaluation and Fleet Triage UI
The system SHALL evaluate each transceiver's TX and RX optical power against device-reported alarm and warning thresholds, classifying `health` strictly into four mutually exclusive states (`ok`, `warning`, `alert`, `no_readings`) while independently computing directional margins (`rx_margin_db`, `tx_margin_db`) and separate directional `<3 dB` low-margin flags (`RX low`, `RX high`, `TX low`, `TX high`), and SHALL expose both an authenticated HTTP/JSON API and a Fleet Optical Health Triage UI with TX/RX power margin bars, 24-hour sparklines, and multi-month optical attenuation trends.

#### Scenario: Low RX optical power surfaces in Alert triage group
- **GIVEN** a transceiver on `edge-par1.example.net` port `Ethernet9` (`SFP-10G-27`) reporting RX power `-40.0 dBm` against a low-alarm threshold of `-21.0 dBm`
- **WHEN** an operator opens the Fleet Optical Health Triage view or calls `GET /api/v1/optical-health?health=alert`
- **THEN** the transceiver appears in the `Alert` group tagged `RX low` with its computed margin bar (`-19.0 dB low`), temperature, bias current, and 24-hour RX sparkline

### Requirement: Inline Port DOM Readings on Device Interfaces View
The Device Ports/Interfaces API and LiveView table SHALL join active transceiver inventory and latest DOM readings onto matching interfaces so operators see form factor, part number, temperature, voltage, TX/RX power (dBm/mW), and bias current inline alongside traffic sparklines, speed, LAG membership, and LLDP neighbors.

#### Scenario: QSFP28 optic rendered inline on Ethernet50/1
- **GIVEN** `Ethernet50/1` on `leaf-lon1-01.example.net` has an active `QSFP-100G-SWDM4` transceiver
- **WHEN** an operator views the Device Ports tab
- **THEN** the `Ethernet50/1` row displays inline DOM readings (`25.1C`, `3.33V`, TX/RX range, and bias current) without requiring navigation to a separate page
