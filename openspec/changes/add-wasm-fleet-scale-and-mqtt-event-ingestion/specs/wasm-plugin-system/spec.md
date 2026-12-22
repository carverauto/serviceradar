# wasm-plugin-system Specification (Delta)

## ADDED Requirements

### Requirement: Concurrent Batch HTTP Host Function
The agent Wasm runtime SHALL provide an opt-in `http_request_batch` host function that executes a bounded batch of HTTP/HTTPS requests concurrently using a host-managed worker pool while enforcing the same per-request allowlist, TLS trust, timeout, body-size, and credential-broker policies as `http_request`.

#### Scenario: Batch HTTP executes concurrently with per-item isolation
- **GIVEN** a plugin assignment granted the `http_request_batch` capability and allowlisted for `192.0.2.0/24`
- **WHEN** the plugin submits a batch of 50 HTTP requests where 49 targets respond `200 OK` and 1 target times out
- **THEN** the host executes the requests concurrently up to the host-clamped concurrency limit
- **AND** returns all 50 ordered per-item results so the 1 timeout does not abort the 49 successful responses

#### Scenario: Disallowed target in batch is denied individually
- **GIVEN** a plugin assignment allowlisted only for `192.0.2.0/24`
- **WHEN** the plugin submits a batch containing one request to `192.0.2.10` and one request to `198.51.100.20`
- **THEN** the host denies the `198.51.100.20` item with an allowlist denial error
- **AND** does not leak network access outside the assignment allowlist

### Requirement: Streaming Plugin Inventory Descriptor Emission
The system SHALL allow Wasm plugins granted `emit_inventory_batch` to emit bounded batches of camera or inventory descriptors mid-execution through the durable edge transport so fleet discovery is not bounded by the single `submit_result` payload size limit.

#### Scenario: Large camera fleet streams descriptors in batches
- **GIVEN** a camera plugin assignment managing 1,000 devices
- **WHEN** the plugin emits 20 batches of 50 camera descriptors via `emit_inventory_batch` and submits a compact summary via `submit_result`
- **THEN** the agent stamps authoritative assignment provenance on every batch before spooling
- **AND** Core ingests all 1,000 descriptors through `StreamAddressReduction` and `Camera.InventoryIngestor` without exceeding `pluginMaxPayloadBytes`

#### Scenario: Streamed descriptors preserve no-secret invariant
- **GIVEN** a plugin emits a camera descriptor batch containing a stream URL with embedded credentials
- **WHEN** the batch is ingested by Core
- **THEN** stream address reduction strips secret material and media path before persisting inventory state

### Requirement: Paginated Fleet Target Input Delivery
The system SHALL support delivering large policy-resolved target sets to a single Wasm plugin assignment through paginated host reads (`get_target_page`) and agent-affinity sharding so fleets exceeding 500 targets per agent do not require spawning dozens of fragmented 100-target assignments.

#### Scenario: Plugin iterates paginated targets beyond inline payload limit
- **GIVEN** a policy resolving 1,500 target devices assigned to one edge agent
- **WHEN** a plugin declaring paginated target support executes `run_check`
- **THEN** the plugin reads targets incrementally via `get_target_page` until exhausted
- **AND** linear memory usage remains bounded to a single page rather than the entire 1,500-device manifest

#### Scenario: Legacy plugin receives inline inputs unchanged
- **GIVEN** a plugin that does not declare paginated target support
- **WHEN** the control plane materializes its assignments
- **THEN** the control plane continues delivering inline `serviceradar.plugin_inputs.v1` chunks without breaking backward compatibility
