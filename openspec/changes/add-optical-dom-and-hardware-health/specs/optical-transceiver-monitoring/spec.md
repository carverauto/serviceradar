## ADDED Requirements

### Requirement: Dual-Path Optical DOM Collection via gNMI and SNMP
The system SHALL collect optical DOM inventory and telemetry via gNMI (`openconfig-platform-transceiver`) and SNMP (`ENTITY-MIB`, `ENTITY-SENSOR-MIB`, vendor DOM MIBs). All readings MUST flow through NATS JetStream and `event_writer` to StarRocks when enabled or CNPG otherwise.
Collectors MUST NOT write metrics directly to either store. Multi-lane optics MUST retain per-lane readings and use worst-lane alerts.

#### Scenario: gNMI streams QSFP28 optical readings through JetStream
- **GIVEN** a switch advertising `openconfig-platform-transceiver` on port `Ethernet1/24` with a 4-lane QSFP28 optic
- **WHEN** `rust/gnmi-collector` receives optical power, bias current, and temperature updates
- **THEN** the readings are published to JetStream and persisted by `event_writer` with device, interface, and lane dimensions
- **AND** `platform.device_transceivers` reflects the latest per-lane readings and worst-lane health status

### Requirement: Optical Margin Evaluation and Fleet Triage UI
Device TX/RX alarm and warning thresholds SHALL determine one `health` state (`ok`, `warning`, `alert`, `no_readings`). The system MUST compute `rx_margin_db`, `tx_margin_db` and independent <3 dB flags (RX low, RX high, TX low, TX high). The authenticated HTTP/JSON API and Fleet Optical Health Triage UI SHALL provide TX/RX margin bars, 24-hour sparklines and multi-month attenuation trends.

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
