## ADDED Requirements

### Requirement: Hardware Entity, Sensor, and Resource Inventory
The system SHALL persist per-device chassis/module/FRU inventory (`platform.device_hardware_entities`), environmental sensors with thresholds and states (`platform.device_sensors`), and forwarding/TCAM hardware resources (`platform.device_hardware_resources`) as Ash resources exposed through RBAC-protected HTTP/JSON APIs and Device Details Health and Inventory tabs.

#### Scenario: Switch chassis modules and TCAM utilization displayed on Device Overview
- **GIVEN** a modular switch reporting two linecard modules, temperature/fan/PSU sensors, and `IPv6 LPM TCAM` at `1%` and `Ingress L3/VLAN QOS` at `4.7%`
- **WHEN** an operator opens the device overview or calls `GET /api/v1/devices/:uid/hardware-health`
- **THEN** module CPU/memory cards, sensor health summaries, and hardware resource utilization bars are returned and rendered

### Requirement: Device Overview Parity with Uptime, CVE Summary, Per-Core CPU, Stacked Memory, and 365-Day Availability Heatmap
The Device Overview API and UI SHALL surface device uptime and derived last-reboot timestamp, CVE severity/KEV/EPSS summary badges linked to `endpoint_vulnerability_assessments`, a 365-day daily calendar Availability Heatmap derived from `device_availability_transitions`, per-core CPU sparklines and stacked memory breakdowns (`Used`, `Buffers`, `Cached`, `Free`, `Swap`) for compute hosts, and per-module CPU/memory trends for network devices.

#### Scenario: 365-day availability heatmap renders daily SLA bands
- **GIVEN** `device_availability_transitions` records spanning 60 days for `sr:leaf-lon1-01` with 54 minutes of downtime on one day
- **WHEN** an operator opens Device Overview or queries `GET /api/v1/devices/:uid/availability-heatmap?days=365`
- **THEN** the calendar heatmap colors each day by availability band (`<95%`, `95%+`, `99%+`, `99.9%+`, `100%`) and reports aggregate uptime percentage and total downtime duration
