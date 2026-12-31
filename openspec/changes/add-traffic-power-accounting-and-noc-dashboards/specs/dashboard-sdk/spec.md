## ADDED Requirements

### Requirement: Observium-Parity NOC Operations Dashboard SDK Pack
`@carverauto/serviceradar-dashboard-sdk` reference packages SHALL include Sensor Tiles and Arc Gauges, Aggregated Backbone Capacity, Fibre Access Optical Power Map (geographic OLT/access district RX thresholds) and Datacentre Power NetMap (utility meter, UPS, ATS, busway, PDU and rack outlet flow).
Packages MUST use canonical SRQL frames and HTTP APIs under ServiceRadar RBAC without embedded database credentials.

#### Scenario: Operator opens Datacentre Power NetMap package
- **GIVEN** configured `platform.power_topology_edges` and live UPS/PDU kW telemetry
- **WHEN** an operator opens the `datacenter-power-netmap` dashboard package
- **THEN** the canvas renders the power distribution flow from utility meter through UPS, ATS, busway, and PDU to rack outlets with live load and fault highlights
