## ADDED Requirements

### Requirement: On-Demand One-Shot Wasm Pre-Flight Probe Dispatch
`serviceradar-agent` SHALL support correlation-ID-tagged on-demand one-shot execution of approved `wazero` (`wasm32-wasi`) Wasm plugins—including `io.serviceradar.declarative-check-runner` and signed first-party or custom protocol probe plugins—enforcing the same memory/CPU limits, strict host/port allowlists, `SecretBroker` (`CredentialBrokerGrant`) host credential injection, and `UploadSignature` verification as scheduled plugins, while returning bounded probe results immediately for Config Hub Stage 3 Pre-Flight verification.

#### Scenario: One-shot pre-flight probe executes with brokered credentials and strict allowlist
- **GIVEN** a Config Hub Stage 3 pre-flight request targeting an approved `serviceradar-agent` vantage point with a `declarative-check-runner` OIDC dry-run probe and a scoped `CredentialBrokerGrant`
- **WHEN** the agent executes the one-shot Wasm probe
- **THEN** `wazero` enforces the assignment memory/CPU timeout and domain/port allowlist, injects the credential strictly through `SecretBroker` host calls, strips secret bytes from logs and diagnostics, and returns a bounded `serviceradar.plugin_result.v1` payload tagged with the pre-flight correlation ID

#### Scenario: Disallowed endpoint in one-shot pre-flight probe is blocked at host boundary
- **GIVEN** a one-shot pre-flight probe whose allowlist permits only `192.0.2.10:443`
- **WHEN** the probe attempts to connect to `198.51.100.25:443` or follow an HTTP redirect outside the allowlist
- **THEN** the agent host ABI denies the outbound connection, strips any brokered credentials, and returns a deterministic allowlist-violation diagnostic to the Pre-Flight Verification Gate

### Requirement: Read-Only Admission Guard for Pre-Flight Wasm Probes
The control plane and `serviceradar-agent` MUST enforce that any Wasm plugin package or assignment bound to a Config Hub Pre-Flight rule declares `probe_mode: "read_only"`, requests only read-only network/diagnostic host capabilities, and has passed staged capability review (`:approved` status and valid `UploadSignature`), rejecting unapproved packages or mutating capability requests before dispatch.

#### Scenario: Unapproved or non-read-only Wasm plugin is rejected as a pre-flight probe
- **GIVEN** a staged or unapproved Wasm plugin package, or a package missing `probe_mode: "read_only"`
- **WHEN** an operator attempts to bind it in the External Dependency Rule Wizard or via the Pre-Flight Rules API
- **THEN** admission control rejects the binding with a validation error linking to Settings -> Agents -> Plugins for capability review under `plugins.approve`
