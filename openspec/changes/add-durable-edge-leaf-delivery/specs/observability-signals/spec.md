## MODIFIED Requirements

### Requirement: Leaf-Compatible Ingress Publishing
Ingress publishers SHALL publish to a configurable NATS endpoint so they can run against a local NATS leaf node at a customer edge site or against the central hub, and telemetry published to a leaf SHALL reach the same consumers and storage as telemetry published to the hub. Publishers SHALL NOT assume co-location with the JetStream stream or hardcode the central endpoint.

#### Scenario: Publisher runs against an edge leaf
- **WHEN** an ingress publisher is configured with a local NATS leaf endpoint
- **THEN** it SHALL publish to that endpoint
- **AND** its telemetry SHALL be stored as if it had been published to the hub, without operators reconfiguring downstream consumers

#### Scenario: Leaf is disconnected from the hub
- **GIVEN** an ingress publisher that publishes to a managed leaf
- **WHEN** the leaf has no connection to the hub
- **THEN** the leaf SHALL accept and store the telemetry
- **AND** it SHALL be delivered after the connection returns, as `edge-leaf-telemetry-delivery` requires
