## ADDED Requirements

### Requirement: Hardware Entity, Sensor, and Resource Inventory
The system SHALL persist per-device chassis/module/FRU inventory (`platform.device_hardware_entities`), environmental sensors with thresholds and states (`platform.device_sensors`), and forwarding/TCAM hardware resources (`platform.device_hardware_resources`) as Ash resources exposed through RBAC-protected HTTP/JSON APIs and Device Details Health and Inventory tabs.

#### Scenario: Switch chassis modules and TCAM utilization displayed on Device Overview
- **GIVEN** a modular switch reporting two linecard modules, temperature/fan/PSU sensors, and `IPv6 LPM TCAM` at `1%` and `Ingress L3/VLAN QOS` at `4.7%`
- **WHEN** an operator opens the device overview or calls `GET /api/v1/devices/:uid/hardware-health`
- **THEN** module CPU/memory cards, sensor health summaries, and hardware resource utilization bars are returned and rendered

### Requirement: Device Overview Parity with Uptime, CVE Summary, Per-Core CPU, Stacked Memory, and 365-Day Availability Heatmap
The Device Overview API and UI SHALL surface device uptime and derived last-reboot timestamp, CVE severity/KEV/EPSS summary badges linked to `endpoint_vulnerability_assessments`, a 365-day daily calendar Availability Heatmap reconstructed from the active availability-history reader (StarRocks when enabled, CNPG otherwise) across UTC day boundaries with an explicit `unknown` (`no_data`) neutral band, per-core CPU sparklines and stacked memory breakdowns (`Used`, `Buffers`, `Cached`, `Free`, `Swap`) for compute hosts, and per-module CPU/memory trends for network devices.
The rollup MUST reconstruct continuous `available`, `unavailable`, and `unknown` state intervals across UTC day boundaries by carrying forward the latest prior state across quiet days with no transition rows, MUST classify only uncovered history (prior to first recorded observation) or explicit `unknown` state intervals in the `unknown` (`no_data`) neutral band, and MUST exclude `unknown` intervals/days from the aggregate uptime percentage denominator so missing history is never counted as uptime or downtime.

#### Scenario: 365-day availability heatmap carries forward quiet days and excludes uncovered history across backends
- **GIVEN** availability transition history (in StarRocks when enabled, or CNPG otherwise) starting 60 days ago for `sr:leaf-lon1-01` with an initial transition to `available`, one 54-minute `unavailable` interval on day 30, and 29 subsequent quiet days with zero transition rows
- **WHEN** an operator opens Device Overview or queries `GET /api/v1/devices/:uid/availability-heatmap?days=365`
- **THEN** the prior `available` state carries forward across all quiet days without transitions so those days render in the `100%` band, day 30 renders in the `95%+` band with 54 minutes downtime, and the 305 prior uncovered days render in the `unknown` (`no_data`) neutral band
- **AND** the reported aggregate uptime percentage is computed strictly over the 60 covered days (excluding the 305 uncovered `unknown` days from the denominator) alongside total observed downtime duration
