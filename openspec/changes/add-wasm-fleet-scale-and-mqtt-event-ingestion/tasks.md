## 1. Wasm Host Concurrent Batch HTTP (`http_request_batch`)
- [ ] 1.1 Define `http_request_batch` capability, request/response JSON wire schema, batch size cap, and host `max_concurrency` clamp in `go/pkg/agent/plugin_runtime_http.go` and `plugin_runtime_execution.go`
- [ ] 1.2 Implement bounded goroutine worker pool execution for `http_request_batch` reusing existing per-request allowlist, TLS trust, body policy, and credential-broker injection enforcement
- [ ] 1.3 Add `HTTP.Batch` wrapper and synthetic unit tests in `plugin-sdk-go` (`go/pkg/plugin/sdk`)
- [ ] 1.4 Add host runtime unit tests covering partial failures, allowlist denial isolation, concurrency cap enforcement, and payload size bounds

## 2. Streaming Inventory Descriptor Emission (`emit_inventory_batch`)
- [ ] 2.1 Define `emit_inventory_batch` capability and host function in `go/pkg/agent` backed by the durable edge telemetry/spool lane with host-stamped provenance (`assignment_id`, `plugin_id`, `agent_id`, `generation`)
- [ ] 2.2 Route streamed camera descriptor batches through `PushLoop` -> Gateway -> Core `Camera.InventoryIngestor` with `StreamAddressReduction` (preserving D3/D8 no-secret invariants)
- [ ] 2.3 Add `EmitCameraDescriptors` helper to `plugin-sdk-go`
- [ ] 2.4 Add end-to-end synthetic tests verifying multi-batch camera descriptor ingestion without exceeding `pluginMaxPayloadBytes` in `submit_result`

## 3. Paginated Fleet Target Feeds and Recording-Aware Sharding
- [ ] 3.1 Add `get_target_page` host function and target-page store on `pluginAssignment` so assignments exceeding inline `ParamsJSON` limits stream target pages into Wasm at bounded memory
- [ ] 3.2 Update `PluginInputs`, `PolicyAssignmentPlanner`, and `PluginAssignmentMaterializer` to support recording/site agent-affinity sharding and paginated target manifests beyond the legacy 100/500 cap
- [ ] 3.3 Add `Targets.EachPage` helper to `plugin-sdk-go` with transparent fallback to inline `serviceradar.plugin_inputs.v1`
- [ ] 3.4 Add Elixir and Go unit tests covering 2,000+ synthetic targets across pages and multi-agent sharding stability

## 4. Native NATS MQTT Event Ingestion
- [ ] 4.1 Add opt-in `nats.mqtt` configuration (`enabled`, `port`, TLS, `maxPayload`, JetStream budget hooks) to `helm/serviceradar/templates/nats.yaml`, `values.yaml`, and edge NATS leaf config templates
- [ ] 4.2 Extend NATS authorization callout and account/user permissions to admit authenticated camera MQTT clients with strict publish-only access to `mqtt.events.<vendor>.<site>.>` and `subscribe.deny: [">"]`
- [ ] 4.3 Add JetStream stream configuration for `mqtt.events.>` and EventWriter processor `ServiceRadar.EventWriter.Processors.AxisMqttEvents` normalizing AXIS MQTT JSON payloads into OCSF Event Log Activity with `PluginDeviceAttribution`
- [ ] 4.4 Add Helm template rendering tests, NATS authorization tests, and EventWriter unit tests with synthetic AXIS MQTT payloads

## 5. Dual-Mode AXIS Plugin (`axis-camera`) and Scale Validation
- [x] 5.1 Update `go/cmd/wasm-plugins/axis` to use `http_request_batch`, `emit_inventory_batch`, and `get_target_page` (with automatic fallback for older agents)
- [x] 5.2 Add `event_mode` (`pull_websocket`, `mqtt_push`, `disabled`) supporting both customer-managed MQTT and opt-in `manage_camera_mqtt_config` VAPIX MQTT client provisioning/health checks (`/axis-cgi/mqtt/client.cgi`, `/axis-cgi/mqtt/event.cgi`)
- [x] 5.3 Add synthetic benchmark/load test sweeping 1,000+ mock VAPIX endpoints through one `axis-camera` Wasm assignment and verifying sweep latency, Wasm memory ceiling, and streamed descriptor completeness
- [x] 5.4 Update plugin manifest, Elixir display contracts, and operator documentation for 8,000-camera sharded deployments and NATS MQTT event setup

## 6. Bulk Camera Onboarding and SRQL Credential Rule Integration
- [x] 6.1 Extend `DeviceLive.IndexCsvImport` (and shared bulk device import service) with camera-relevant columns (`mac`, `vendor_name`, `model`, `zone`, optional port metadata) and chunked Oban background bulk upsert supporting 8,000+ rows with progress reporting
- [x] 6.2 Add a downloadable camera CSV template and "Bulk Import Cameras" entrypoint accessible from `/cameras`, `/devices`, and `/settings/networks/credentials`
- [x] 6.3 Add pre/post-import SRQL credential rule match preview (with 1-click link to create a pre-filled SRQL credential rule when unmatched) and automatic coalesced `PluginCredentialRuleReconcileWorker` enqueue on import completion
- [x] 6.4 Add `serviceradar-cli devices import --file <cameras.json|cameras.csv>` in `js/cli/` (`@carverauto/serviceradar-cli`) with JSON + CSV support, dry-run validation, and auto-reconcile backed by a shared bulk import API endpoint (the SRQL rule match summary follows 6.3's preview API), plus synthetic multi-thousand-row import + SRQL reconciliation tests
