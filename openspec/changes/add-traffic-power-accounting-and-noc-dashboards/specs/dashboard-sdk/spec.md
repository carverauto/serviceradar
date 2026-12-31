## ADDED Requirements

### Requirement: Observium-Parity NOC Operations Dashboard SDK Pack
The system SHALL provide reference dashboard packages authored with `@carverauto/serviceradar-dashboard-sdk` for Observium-parity network operations including Sensor Tiles and Arc Gauges, Aggregated Backbone Capacity, Fibre Access Optical Power Map (geographic OLT/access district RX thresholds), and Datacentre Power NetMap (end-to-end utility meter, UPS, ATS, busway, PDU, and rack outlet flow).
All packages MUST consume canonical SRQL frames and HTTP APIs without bypassing ServiceRadar RBAC or embedding direct database credentials.

#### Scenario: Operator opens Datacentre Power NetMap package
- **GIVEN** configured `platform.power_topology_edges` and live UPS/PDU kW telemetry
- **WHEN** an operator opens the `datacenter-power-netmap` dashboard package
- **THEN** the canvas renders the power distribution flow from utility meter through UPS, ATS, busway, and PDU to rack outlets with live load and fault highlights
