## ADDED Requirements

### Requirement: Backbone NetMap Reference Dashboard Package
The system SHALL provide a reference `backbone-netmap` dashboard package authored with `@carverauto/serviceradar-dashboard-sdk` that consumes supported SRQL frames (`in:devices`, `in:interfaces`, `in:timeseries_metrics` / `in:snmp_metrics` / `in:gnmi_metrics`) and canonical live/replay topology utilization APIs (`GET /api/v1/topology/replay`) to render georeferenced devices and backbone links on Mapbox GL / deck.gl with node CPU/memory/uptime cards, speed-scaled utilization-colored links, error/discard outline alerts, switchable lenses, and historical replay controls.
Clicking a node or link MUST drill down to the canonical Device Details or Interface Details view without duplicating backend authorization logic.

#### Scenario: Operator views US backbone map with utilization and error overlay
- **GIVEN** georeferenced backbone routers with active interface telemetry and topology links
- **WHEN** an operator opens the `backbone-netmap` dashboard package
- **THEN** each site/node renders at its PostGIS coordinates with CPU, memory, and uptime indicators
- **AND** links scale by configured capacity, color by utilization band, and highlight links experiencing packet errors or discards
