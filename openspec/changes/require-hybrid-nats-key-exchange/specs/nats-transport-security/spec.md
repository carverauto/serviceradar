## ADDED Requirements

### Requirement: Managed Rust NATS connections prefer hybrid key exchange
The managed Rust NATS client SHALL prefer TLS 1.3 X25519MLKEM768 while preserving its configured peer trust, endpoint identity and certificate-policy enforcement.

#### Scenario: Compatible broker and allowed identity
- **WHEN** the managed Rust client connects to a broker that offers X25519MLKEM768 using a trusted and authorized certificate
- **THEN** the TLS session uses X25519MLKEM768 and can complete a NATS round trip

#### Scenario: Hybrid broker with an unauthorized certificate
- **WHEN** the peer offers X25519MLKEM768 but fails the configured certificate policy
- **THEN** the client refuses the connection

### Requirement: Direct Rust collector TLS connections prefer hybrid key exchange
The BMP, flow, log, and trap collector NATS clients SHALL prefer TLS 1.3 X25519MLKEM768 on their direct TLS connections and retain their configured peer trust, TLS requirements, PEM reload behavior, and NATS authentication. This includes the log collector's syslog and embedded OTLP publishers and its separate rules watcher.

#### Scenario: Collector publishes on a hybrid-capable broker
- **WHEN** a collector connects directly with deployment-provided PEM credentials and its configured NATS authentication
- **THEN** it negotiates X25519MLKEM768 when the broker supports it and can publish using its existing permissions

#### Scenario: Rules watcher connects to a hybrid-capable broker
- **WHEN** the log collector opens its separate NATS rules watch on a broker that supports X25519MLKEM768
- **THEN** its watch connection also negotiates X25519MLKEM768 and receives rule updates with its existing permissions

#### Scenario: Collector reconnects with rotated PEM files
- **WHEN** the collector's PEM credentials are rotated and it establishes a new TLS connection
- **THEN** it uses the current files and the existing certificate and hostname checks still apply

#### Scenario: Compatible broker offers classical groups
- **WHEN** a collector connects to a compatibility-mode broker that offers a mutually supported classical group
- **THEN** the connection can use that group with its configured authentication

### Requirement: Opt-in hybrid-only NATS client listener
The chart SHALL allow operators to require TLS 1.3 and X25519MLKEM768 on the NATS client listener. Existing deployments SHALL retain compatibility mode unless they explicitly select strict mode.

#### Scenario: A classical-only peer reaches a strict listener
- **WHEN** a client without X25519MLKEM768 connects to a strict NATS listener
- **THEN** TLS negotiation fails before a NATS session is established

#### Scenario: Strict listener accepts the hybrid group
- **WHEN** an authorized, hybrid-capable client connects to the strict listener
- **THEN** it negotiates X25519MLKEM768 and the existing NATS authentication and authorization policy applies
