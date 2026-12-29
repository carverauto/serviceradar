## ADDED Requirements

### Requirement: Select Synology ingestion listeners
The Synology package builder SHALL publish only explicitly selected ingestion ports on a specific private LAN address, independently of remote agent enrollment.

#### Scenario: Select particular senders
- **WHEN** the operator selects one or more syslog, OTLP/gRPC or trap ports
- **THEN** the SPK publishes only those listeners for ingestion on the requested host address
- **AND** syslog uses TCP and UDP, OTLP uses the existing TLS configuration and traps use UDP
- **AND** database, messaging, health and flow endpoints remain private

#### Scenario: Invalid or absent listener options
- **WHEN** no ingestion port is requested
- **THEN** the project exposes no ingestion listener
- **AND** a selected port without a valid address, outside the port range or conflicting with another selected binding fails the build before writing an SPK
