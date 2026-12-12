## ADDED Requirements

### Requirement: Interface identity on host network counters
Sysmon SHALL publish a positive kernel index when known on every per-interface
byte and packet counter through the existing JetStream metric envelope. It
SHALL retain the interface name, direction, counter width and original series
semantics. EventWriter SHALL preserve one point per observation.

#### Scenario: Kernel index is available
- **WHEN** the sampled interface has a valid kernel index
- **THEN** all four cumulative counters carry that index and the interface name

#### Scenario: A compatible agent reports a name only
- **WHEN** an attested host counter has no index
- **THEN** EventWriter MAY use a unique positive index from a current exact name on the agent's linked device
- **AND** missing, stale and ambiguous matches remain unbound without dropping the sample
- **AND** an explicit index is never replaced
