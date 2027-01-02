## ADDED Requirements

### Requirement: Typed NCM Configuration Staging and Batch Builder
The Go Wasm SDK (`serviceradar-sdk-go`) MUST provide a TinyGo-compatible `StageNetworkConfig` streaming helper and `NetworkConfigBatch` / `NetworkConfigEntry` result builders conforming to `serviceradar.ncm_config_batch.v1`, automatically chunking writes at or below `1 MiB` per `artifact_write` call, computing streaming SHA-256 digests, aborting streams on error, and preventing raw configuration bodies from entering `Result.Details`.

#### Scenario: Multi-megabyte config streams in bounded chunks with verified SHA-256
- **GIVEN** a Go/TinyGo Wasm plugin calling `sdk.StageNetworkConfig` with a `5 MiB` UTF-8 configuration body and `ConfigKindRunning`
- **WHEN** the helper opens an artifact stream under `ncm-config/running/<32-hex>`
- **THEN** it writes five `1 MiB` chunks via `artifact_write`, commits with the computed lowercase hex SHA-256 and exact byte size, and returns a `NetworkConfigEntry` containing only metadata and the committed artifact reference

#### Scenario: Stream write failure aborts cleanly and omits raw body from errors
- **GIVEN** a `StageNetworkConfig` call whose second `artifact_write` chunk returns a host error
- **WHEN** the helper handles the write failure
- **THEN** it invokes `artifact_abort` on the open handle, returns a typed error containing no configuration text, and allows the caller to emit a `complete: false` batch preserving earlier committed entries for Core cleanup

### Requirement: Local Host Test Harness for NCM Config Staging
The Go Wasm SDK local test host MUST simulate `artifact_open`, `artifact_write`, `artifact_commit`, and `artifact_abort` for `StageNetworkConfig` so plugin authors can unit-test chunking, SHA-256 verification, partial-batch failure cleanup, and `serviceradar.ncm_config_batch.v1` serialization without a live `serviceradar-agent`.

#### Scenario: Unit test verifies staged artifact bytes and result envelope locally
- **GIVEN** a plugin test using the Go SDK `local_host` harness
- **WHEN** the test executes a plugin action that stages two configs via `sdk.StageNetworkConfig` and attaches them with `result.WithNcmConfigBatch(batch)`
- **THEN** the harness exposes the reassembled artifact bytes and SHA-256 per object key and confirms the serialized `serviceradar.plugin_result.v1` JSON contains no raw config body
