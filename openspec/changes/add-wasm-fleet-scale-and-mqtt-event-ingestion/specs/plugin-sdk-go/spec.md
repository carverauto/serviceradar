# plugin-sdk-go Specification (Delta)

## ADDED Requirements

### Requirement: Batch HTTP Client Wrapper
The SDK MUST provide a TinyGo-compatible `HTTP.Batch` wrapper that serializes a slice of HTTP requests to the `http_request_batch` host function and returns ordered per-item responses and errors.

#### Scenario: Plugin executes a batch of HTTP requests
- **GIVEN** a plugin calls `sdk.HTTP.Batch(requests, opts)` with multiple camera endpoints
- **WHEN** the host executes the batch
- **THEN** the SDK returns an ordered slice of responses matching each input request with individual error status preserved

### Requirement: Streaming Inventory Emission Wrapper
The SDK MUST expose a helper to emit bounded batches of normalized inventory or camera descriptors through the `emit_inventory_batch` host function during execution.

#### Scenario: Plugin flushes descriptors per target page
- **GIVEN** a fleet plugin has collected 50 camera descriptors from a target page
- **WHEN** the plugin calls `sdk.EmitCameraDescriptors(descriptors)`
- **THEN** the SDK sends the batch to the host function and returns an error only if host admission fails

### Requirement: Paginated Target Reader
The SDK MUST provide a target pagination helper that reads pages from `get_target_page` when supported by the host and transparently falls back to inline `serviceradar.plugin_inputs.v1` items on older hosts.

#### Scenario: Paginated reader falls back to inline inputs
- **GIVEN** a plugin runs on an agent that does not expose `get_target_page`
- **WHEN** the plugin iterates targets through the SDK target reader
- **THEN** the SDK yields the inline `inputs[].items[]` targets without failing execution
