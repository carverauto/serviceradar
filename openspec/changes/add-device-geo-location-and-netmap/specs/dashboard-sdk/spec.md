## ADDED Requirements

### Requirement: Backbone NetMap Reference Dashboard Package
The `backbone-netmap` package SHALL use `@carverauto/serviceradar-dashboard-sdk`, SRQL device, interface and timeseries/SNMP/gNMI metric frames, and live/replay topology APIs (`GET /api/v1/topology/replay`). Mapbox GL / deck.gl MUST show CPU/memory/uptime cards, speed-scaled links colored by utilization, error/discard outlines, lenses and replay controls.
Node/link clicks MUST open Device/Interface Details using canonical authorization.

#### Scenario: Operator views US backbone map with utilization and error overlay
- **GIVEN** georeferenced backbone routers with active interface telemetry and topology links
- **WHEN** an operator opens the `backbone-netmap` dashboard package
- **THEN** each site/node renders at its PostGIS coordinates with CPU, memory, and uptime indicators
- **AND** links scale by configured capacity, color by utilization band, and highlight links experiencing packet errors or discards
