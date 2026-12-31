# Change: Add Optical Transceiver DOM Monitoring, Hardware Entity/Sensor Inventory, and Device Overview Parity

## Why
Network and systems operators replacing Observium rely daily on optical transceiver diagnostics (TX/RX dBm power margin bars, `<3 dB` warning triage, 24-hour sparklines, multi-month attenuation trends, and inline QSFP28/SFP+ readings on the Ports view) alongside rich device overview telemetry (chassis/module CPU and memory, per-core server CPU sparklines, stacked memory breakdown, TCAM/hardware resource tables, `ENTITY-MIB` FRU inventory, uptime/last-reboot, CVE badges, and a 365-day availability heatmap). ServiceRadar's `rust/gnmi-collector` already probes `openconfig-platform-transceiver` and `openconfig-qos`, and `serviceradar_core` already persists CVE assessments and availability transitions, but optical DOM, hardware sensors, `ENTITY-MIB` inventory, and these operator views do not yet exist.

## What Changes
- Add dual-path Optical Transceiver DOM collection (gNMI `openconfig-platform-transceiver` streaming in `rust/gnmi-collector` plus SNMP `ENTITY-MIB` / `ENTITY-SENSOR-MIB` / Cisco / Juniper / Arista DOM polling in `go/pkg/mapper` & SNMP collector) publishing all optical readings through NATS JetStream and `event_writer` to StarRocks (when enabled) or CNPG.
- Persist current transceiver inventory and alarm/warning thresholds in `platform.device_transceivers`, hardware environmental sensors (temperature, fan, PSU, voltage, current) in `platform.device_sensors`, chassis/FRU modules in `platform.device_hardware_entities`, and forwarding/TCAM utilization in `platform.device_hardware_resources`.
- Add `HOST-RESOURCES-MIB`, `ENTITY-MIB`, `ENTITY-SENSOR-MIB`, and seeded vendor CPU/memory/environmental SNMP templates (building on `add-device-environmental-snmp-metrics`) with table-walk support.
- Expose authenticated HTTP/JSON APIs and SRQL entities (`in:transceivers`, `in:device_sensors`, `in:device_hardware_entities`, `in:device_hardware_resources`) for optical health, hardware inventory, and 365-day availability rollups.
- Upgrade Device Details and Fleet UI with:
  - Fleet Optical Health Triage page (`Triage`, `List`, `Fleet Map` views, `<3 dB` margin filters, TX/RX power margin bars, 24h sparklines, multi-month optical attenuation trend graph).
  - Inline transceiver DOM metadata and lane readings inside the Device Ports/Interfaces table.
  - Observium-parity Device Overview & Server Overview cards (uptime & last reboot, CVE severity/KEV/EPSS badges, 365-day calendar availability heatmap, per-module CPU/memory, 32-core+ per-core CPU sparklines, stacked memory breakdown, TCAM/resource bars, and Health/Inventory tabs).

## Impact
- Affected specs: `optical-transceiver-monitoring` (new), `device-inventory`, `snmp-checker`, `srql`
- Affected code:
  - `rust/gnmi-collector/src/` (`openconfig-platform-transceiver` and `openconfig-platform` projections)
  - `go/pkg/mapper/` and `go/pkg/agent/` (SNMP `ENTITY-MIB`, `ENTITY-SENSOR-MIB`, `HOST-RESOURCES-MIB`, vendor DOM/TCAM walkers)
  - `elixir/serviceradar_core/lib/serviceradar/` (`inventory/transceiver.ex`, `inventory/device_sensor.ex`, `inventory/hardware_entity.ex`, `inventory/hardware_resource.ex`, `event_writer` processors, `snmp_profiles/builtin_templates.ex`)
  - `rust/srql/src/query/` (`transceivers.rs`, `device_sensors.rs`, `device_hardware_entities.rs`, `device_hardware_resources.rs`, `device_availability_history.rs`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/` and `live/optical_health_live/`, `live/device_live/`
