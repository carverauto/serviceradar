## ADDED Requirements

### Requirement: Typed NCM Configuration Staging and Batch Builder
The Rust Wasm SDK (`serviceradar-sdk-rust`) MUST provide a `wasm32-wasip1`-compatible `stage_network_config` streaming helper and `NetworkConfigBatch` / `NetworkConfigEntry` result builders conforming to `serviceradar.ncm_config_batch.v1` with wire-for-wire JSON parity with `serviceradar-sdk-go`, automatically chunking writes at or below `1 MiB` per `artifact_write` call, computing streaming SHA-256 digests, aborting streams on error, and preventing raw configuration bodies from entering `Result.details`.

#### Scenario: Rust Wasm plugin stages multi-megabyte config with Go SDK wire parity
- **GIVEN** a Rust Wasm plugin calling `stage_network_config` with a `3 MiB` configuration body, `ConfigKind::Startup`, `ConfigFormat::CliText`, `vendor_syntax: Some("juniper_junos")`, and `secrets_masked: false`
- **WHEN** the helper streams chunks through `artifact_open`, `artifact_write`, and `artifact_commit`
- **THEN** it emits three `1 MiB` chunks under `ncm-config/startup/<32-hex>`, commits with the lowercase hex SHA-256 and exact byte length, and produces a `NetworkConfigBatch` JSON envelope byte-compatible with `serviceradar-sdk-go` conformance fixtures

#### Scenario: Non-UTF-8 or oversized configuration is rejected before opening a stream
- **GIVEN** a Rust Wasm plugin passing a `20 MiB` payload exceeding the `16 MiB` SDK ceiling to `stage_network_config`
- **WHEN** `stage_network_config` validates the input
- **THEN** it returns an error before invoking `artifact_open` and leaves no orphaned artifact handles

### Requirement: Local Test Harness and Cross-SDK Conformance Tests for NCM Config Staging
The Rust Wasm SDK local harness and conformance suite MUST simulate artifact staging for `stage_network_config` and verify cross-SDK JSON schema compatibility against shared `serviceradar.ncm_config_batch.v1` fixtures.

#### Scenario: Conformance test validates Rust batch output against shared schema fixture
- **GIVEN** the `serviceradar-sdk-rust` conformance test suite
- **WHEN** `cargo test` runs the `serviceradar.ncm_config_batch.v1` serialization and local-harness staging tests
- **THEN** all chunking, abort-on-failure, partial-batch `complete: false`, and JSON field-name assertions pass
