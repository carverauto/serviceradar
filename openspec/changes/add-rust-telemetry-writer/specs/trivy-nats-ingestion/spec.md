## MODIFIED Requirements

### Requirement: Trivy Operator reports are published to JetStream

The system SHALL publish Trivy Operator report resources to NATS JetStream subjects under `trivy.report.>` using a dedicated Trivy sidecar service. The sidecar SHALL encode the report envelope as an OTLP KeyValueList protobuf, including nested arrays, summaries, and correlation fields. The writer SHALL retain its deterministic event identity and pass binary report data to the Core owner.

#### Scenario: Vulnerability report is published

- **GIVEN** Trivy Operator has created a `VulnerabilityReport` resource
- **WHEN** the Trivy sidecar observes the report revision
- **THEN** it SHALL publish one protobuf message to `trivy.report.vulnerability`
- **AND** the message SHALL include cluster, namespace, report identity, and raw report payload fields

#### Scenario: Cluster-scoped report is published

- **GIVEN** Trivy Operator has created a cluster-scoped report kind supported by the sidecar
- **WHEN** the sidecar observes the report revision
- **THEN** it SHALL publish one protobuf message to `trivy.report.cluster.<kind>`
