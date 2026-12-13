## ADDED Requirements

### Requirement: Elixir release images ship the qualified runtime
ServiceRadar SHALL compile and package its Elixir releases with Elixir 1.20.5 and Erlang/OTP 29.1.3 for the supported release architectures.

#### Scenario: Building a candidate release
- **WHEN** the canonical release pipeline builds the Elixir service images
- **THEN** their packaged runtimes SHALL report the pinned Elixir and Erlang/OTP versions
- **AND** each supported image variant SHALL boot and load the native libraries required by its service

#### Scenario: Qualifying the NATS TLS client
- **WHEN** a packaged ServiceRadar BEAM client connects to an isolated hybrid-only NATS listener using TLS 1.3 with peer verification
- **THEN** the TLS connection SHALL negotiate `X25519MLKEM768` on initial connection and reconnect
- **AND** a JetStream publish and consume SHALL succeed

#### Scenario: Rolling the candidate into a deployment
- **WHEN** the verified candidate digests are rolled from the OTP 28 baseline
- **THEN** old and new BEAM nodes SHALL remain connected while both are active
- **AND** the rolled workloads SHALL pass readiness and NATS connectivity checks after convergence
