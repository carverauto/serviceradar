## ADDED Requirements

### Requirement: ServiceRadar NATS cluster routes require hybrid TLS
ServiceRadar-managed NATS cluster routes SHALL require TLS 1.3 and
`X25519MLKEM768` by default whenever cluster routing is enabled.

#### Scenario: A trusted route peer supports the required group
- **WHEN** a broker with a trusted peer certificate joins a strict cluster
- **THEN** it negotiates `X25519MLKEM768` and can carry JetStream traffic

#### Scenario: A route peer offers classical groups only
- **WHEN** a broker with a trusted certificate offers only classical key exchange to a strict route
- **THEN** the route fails during TLS negotiation

### Requirement: ServiceRadar NATS leaf links require hybrid TLS
ServiceRadar-managed inbound leaf listeners and outbound leaf links SHALL
require TLS 1.3 and `X25519MLKEM768` by default whenever leaf links are enabled.

#### Scenario: A CLI-installed leaf reconnects after upgrade
- **WHEN** the supported leaf starts with its managed configuration and a trusted hub
- **THEN** it negotiates `X25519MLKEM768` and retains its scoped publish and subscribe permissions

#### Scenario: One side of a strict leaf connection lacks the group
- **WHEN** a strict hub or leaf connects to a trusted peer offering only classical key exchange
- **THEN** the TLS handshake fails before the leaf session is established

### Requirement: Route and leaf migration requires explicit compatibility settings
ServiceRadar operators SHALL be able to select compatibility for routes and
leaf links independently while upgrading peers or restoring service.

#### Scenario: An operator selects compatibility for a topology
- **WHEN** an operator explicitly selects compatibility for routes or leaf links
- **THEN** the selected topology can negotiate a mutually supported classical group with its existing mTLS and authorization checks
- **AND** any strict topology retains its required group

#### Scenario: A strict peer fails to reconnect
- **WHEN** a route or leaf TLS negotiation fails
- **THEN** the broker keeps the configured strict policy on subsequent attempts

#### Scenario: Customer-operated clients and devices send telemetry
- **WHEN** operators enforce hybrid key exchange on broker routes or qualified leaf links
- **THEN** the NATS client listener retains its independently configured TLS policy
- **AND** collector ingress retains its independently configured protocol and transport
