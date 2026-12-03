## ADDED Requirements

### Requirement: Managed Rust NATS connections prefer hybrid key exchange
The managed Rust NATS client SHALL prefer TLS 1.3 X25519MLKEM768 while preserving its configured peer trust, endpoint identity and certificate-policy enforcement.

#### Scenario: Compatible broker and allowed identity
- **WHEN** the managed Rust client connects to a broker that offers X25519MLKEM768 using a trusted and authorized certificate
- **THEN** the TLS session uses X25519MLKEM768 and can complete a NATS round trip

#### Scenario: Hybrid broker with an unauthorized certificate
- **WHEN** the peer offers X25519MLKEM768 but fails the configured certificate policy
- **THEN** the client refuses the connection

### Requirement: Opt-in hybrid-only NATS client listener
The chart SHALL allow operators to require TLS 1.3 and X25519MLKEM768 on the NATS client listener. Existing deployments SHALL retain compatibility mode unless they explicitly select strict mode.

#### Scenario: A classical-only peer reaches a strict listener
- **WHEN** a client without X25519MLKEM768 connects to a strict NATS listener
- **THEN** TLS negotiation fails before a NATS session is established

#### Scenario: Strict listener accepts the hybrid group
- **WHEN** an authorized, hybrid-capable client connects to the strict listener
- **THEN** it negotiates X25519MLKEM768 and the existing NATS authentication and authorization policy applies
