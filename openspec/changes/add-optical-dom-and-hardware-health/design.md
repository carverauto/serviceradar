## Context
Observium's highest-signal day-to-day views for network engineers are its Device Overview, Server Overview, Interface Inventory with inline DOM, and Fleet Optical Health Triage. ServiceRadar already collects sysmon metrics, IF-MIB counters, CVE evaluations (`endpoint_vulnerability_assessments`), and availability transitions (`device_availability_transitions`), and `rust/gnmi-collector` already negotiates `openconfig-platform-transceiver` capabilities.

## Goals / Non-Goals
- Goals:
  - Unify gNMI streaming DOM and SNMP polled DOM behind one canonical transceiver inventory & time-series metric model so fleet optical health works identically across modern Arista/Nokia/Juniper/Cisco switches and legacy SNMP-only gear.
  - Keep all time-series readings (optical TX/RX dBm, bias mA, temperature C, sensor readings, TCAM %) strictly on the NATS JetStream -> `event_writer` -> StarRocks/CNPG telemetry path; store current-state inventory/thresholds/health status in CNPG.
  - Deliver API-first endpoints and SRQL entities so both LiveView UI and Dashboard SDK packages render optical health, sensors, and hardware health without duplicating logic.
- Non-Goals:
  - Writing metrics directly from SNMP/gNMI collectors to CNPG or StarRocks (strictly forbidden; JetStream-first only).
  - Replacing `endpoint_vulnerability_assessments` or `device_availability_transitions`; extend and surface them cleanly on Device Overview.

## Decisions
- Decision: Model multi-lane optics (QSFP28/QSFP-DD 4-lane and 8-lane) with one row per transceiver in `platform.device_transceivers` plus structured per-lane `lane_readings` JSONB for current-state summary (min/max TX/RX, worst-lane status) and lane-tagged time-series metrics (`transceiver.rx_power_dbm`, `transceiver.tx_power_dbm`, `transceiver.bias_ma`, `transceiver.temp_c`, `transceiver.voltage_v`) on JetStream.
  - Rationale: Keeps fleet triage queries fast (`O(transceivers)`) while preserving full per-lane 24h sparklines and multi-month attenuation trends in StarRocks/Timescale.
- Decision: Evaluate optical margin health (`alert`, `warning`, `low_margin_3db`, `ok`, `no_readings`) and directional margins (`rx_margin_db`, `tx_margin_db`) solely from device-reported SFF-8472 / OpenConfig alarm & warning thresholds.
  - Rationale: Eliminates manual threshold configuration per optic type (SR vs LR vs ZR) while surfacing links approaching failure (`<3 dB` RX or TX margin) before they flap, even when overall status is not yet `warning` or `alert`.
- Decision: Derive the 365-day calendar Availability Heatmap from daily rollups of `platform.device_availability_transitions` (percentage uptime + downtime minutes per UTC day) with color bands (`<95%`, `95%+`, `99%+`, `99.9%+`, `100%`) plus an explicit `unknown` (`no_data`) neutral band for days without observations; exclude `unknown` days from the aggregate uptime percentage denominator.
  - Rationale: Zero new probe infrastructure; reuses canonical merged/per-agent availability transitions already collected without silently counting missing history as uptime or downtime.

## Risks / Trade-offs
- SNMP optical sensor correlation across vendors (`entPhysicalContainedIn` parent/child chains linking `entSensorValue` to `ifIndex`) -> Encapsulate vendor mapping tables (`ENTITY-MIB` standard, Cisco Nexus/IOS-XE, Juniper `jnxDomCurrentTable`, Arista `ARISTA-ENTITY-SENSOR-MIB`) with deterministic synthetic MIB unit fixtures.
- High-core-count servers (64-256 vCPUs) rendering per-core sparklines -> Bound inline sparkline series points per core (e.g., 24 buckets) and use lightweight SVG/Canvas sparkline strips so LiveView diffs stay tiny.

## Migration Plan
1. Add CNPG current-state tables (`device_transceivers`, `device_sensors`, `device_hardware_entities`, `device_hardware_resources`) and daily availability rollup view/query.
2. Add gNMI `openconfig-platform-transceiver` projection and SNMP `ENTITY-MIB` / `ENTITY-SENSOR-MIB` / `HOST-RESOURCES-MIB` / vendor DOM walkers emitting JetStream telemetry + inventory snapshots.
3. Expose Ash resources, HTTP/JSON APIs, and SRQL entities.
4. Build Fleet Optical Health Triage UI, inline Ports DOM rows, and Device/Server Overview parity cards.
