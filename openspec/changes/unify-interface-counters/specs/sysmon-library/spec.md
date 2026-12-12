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

#### Scenario: Dedicated guest traffic stays distinct from host identity
- **WHEN** a classified virtual guest port has a kernel index, a bridge master and a supported TAP or veth name
- **THEN** Sysmon reports that port's own cumulative counters
- **AND** host identity selection still excludes guest addresses and ordinary container ports

#### Scenario: An Ethernet media type does not imply a physical guest NIC
- **WHEN** an IF-MIB Ethernet interface has an exact guest TAP or veth slot name
- **THEN** Mapper preserves the reported media type and classifies the port as virtual
- **AND** a Sysmon refresh retains the MAC observed by Mapper without using it for host identity

#### Scenario: A current indexed observation maintains interface ownership
- **WHEN** an attested host sample contains an explicit positive index and a physical, tunnel or dedicated guest port observation
- **THEN** EventWriter refreshes the linked device's interface inventory after processing the telemetry
- **AND** a newer observation may replace a reused Sysmon port without erasing another inventory source's unrelated facts
- **AND** replayed, expired, conflicting or name-resolved samples cannot renew that ownership
