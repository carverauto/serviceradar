## ADDED Requirements

### Requirement: Select Synology ingestion listeners
The Synology package builder SHALL publish only explicitly selected ingestion ports on a specific private LAN address, independently of remote agent enrollment.

#### Scenario: Select valid ingestion listeners
- **WHEN** the operator selects one or more valid, nonconflicting syslog, OTLP/gRPC or trap ports with a valid private LAN address
- **THEN** the SPK publishes only those listeners for ingestion on the requested host address
- **AND** syslog uses TCP and UDP, OTLP uses the existing TLS configuration and traps use UDP
- **AND** database, messaging, health and flow endpoints remain private

#### Scenario: Absent listener options
- **WHEN** no ingestion port is requested
- **THEN** the project exposes no ingestion listener

#### Scenario: Invalid listener options
- **WHEN** the operator selects an ingestion port without a valid private LAN address, outside the valid port range, or conflicting with another selected binding
- **THEN** the build fails before writing an SPK
