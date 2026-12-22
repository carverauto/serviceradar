# Change: Scale Wasm Fleet Plugins and Add Native NATS MQTT Event Ingestion

## Why

Enterprise deployments with up to 8,000+ AXIS cameras (including 24/7 continuous NVR recording) expose four scaling walls in the current WebAssembly plugin pipeline:

1. **Control-plane chunking caps**: `PluginAssignmentMaterializer` defaults `chunk_size` to 100 and `PluginInputs` clamps `@max_items_per_input` to 500 and `@hard_limit_bytes` to 1 MB, splitting 8,000 cameras into 80 separate `PluginAssignment` rows contending for agent execution slots.
2. **Monolithic result payload cap**: `pluginMaxPayloadBytes` (2 MB) caps `submit_result`, preventing a single Wasm assignment from emitting descriptors for thousands of cameras (~1 KB/camera).
3. **Single-threaded synchronous Wasm HTTP**: TinyGo/WASI `http_request` executes one blocking request at a time; polling 8,000 cameras sequentially at ~0.4-0.5s/camera takes ~55-65 minutes. (Rewriting the guest in Rust does not fix this because both languages share the same single-threaded Wazero host ABI.)
4. **Pull WebSocket event fan-out**: Opening persistent `/vapix/ws-data-stream` WebSockets from Wasm does not scale to thousands of cameras per agent, even though continuous video recording already runs natively in Go (`camera_relay_rtsp`) + Elixir NVR (`serviceradar_recording`) and `nats-server` natively supports MQTT 3.1.1 bridged into JetStream.

Upgrading the Wasm host runtime ABI and adding native NATS MQTT event ingestion lets ServiceRadar keep vendor dialects cleanly sandboxed in Wasm without building bespoke native Go add-ons per camera vendor, while supporting both pull-based WebSocket/polling events (for small or egress-restricted deployments) and push-based MQTT events (for 8,000-camera enterprise fleets).

## What Changes

- **Host-side concurrent batch HTTP (`http_request_batch`)**: Add a bounded concurrent HTTP batch host function in `go/pkg/agent` and a matching wrapper in `plugin-sdk-go` so Wasm fleet plugins can fan out HTTP/HTTPS requests across a host Go worker pool while preserving per-request allowlist, TLS trust, timeout, and credential-broker checks.
- **Streaming inventory/descriptor emission**: Add a streaming descriptor host call (extending the existing durable `emit_telemetry` / edge-spool lane) so fleet plugins emit camera descriptors in bounded batches mid-run instead of packing an entire fleet into one `submit_result` payload.
- **Paginated fleet target delivery & sharding**: Support paginated/cursor target reads over large target sets and recording-affinity agent sharding in `PolicyAssignmentPlanner` / `PluginAssignmentMaterializer`, removing the forced 100-camera assignment explosion.
- **Native NATS MQTT listener & strict subject isolation**: Add opt-in TLS-authenticated `mqtt {}` listener support to ServiceRadar NATS hub and edge leaf configurations, isolated via NATS authorization callout so camera MQTT clients can publish only to a narrow vendor/site ingress prefix (`mqtt.events.<vendor>.<site>.>`) with zero subscribe access to internal subjects.
- **JetStream MQTT-to-OCSF EventWriter processor**: Add a dedicated EventWriter processor for `mqtt.events.axis.>` that normalizes AXIS OS MQTT JSON event payloads into OCSF Event Log Activity rows (`ocsf_events` / StarRocks `events`) with canonical `PluginDeviceAttribution`.
- **Dual-mode AXIS event collection**: Extend `axis-camera` with explicit `event_mode` (`pull_websocket`, `mqtt_push`, `disabled`), preserving `pull_websocket` for cameras without outbound access and supporting both customer-managed MQTT configuration and opt-in declarative VAPIX MQTT client provisioning/verification (`manage_camera_mqtt_config: true`) in `mqtt_push` mode.
- **Bulk camera onboarding integrated with SRQL credential rules**: Extend ServiceRadar's existing CSV device importer (`DeviceLive.IndexCsvImport`) and `/settings/networks/credentials` + `/cameras` workflows to support 8,000-row chunked background bulk camera imports (`ip`, `hostname`, `mac`, `vendor_name`, `model`, `zone`, `partition`, `tags`), preview matching SRQL-scoped credential rules before commit (or pre-fill a new rule query), and automatically trigger `PluginCredentialRuleReconcileWorker` upon completion so newly imported cameras begin discovery immediately.

## Impact

- Affected specs:
  - `wasm-plugin-system` (ADDED requirements)
  - `plugin-sdk-go` (ADDED requirements)
  - `axis-camera-plugin` (ADDED requirements)
  - `device-inventory` (ADDED requirements)
  - `nats-mqtt-event-ingestion` (NEW capability)
- Affected code:
  - `go/pkg/agent/plugin_runtime*.go`, `go/pkg/agent/push_loop_plugin_*.go`
  - `go/pkg/plugin/sdk/` (`plugin-sdk-go`)
  - `go/cmd/wasm-plugins/axis/`
  - `elixir/serviceradar_core/lib/serviceradar/plugins/plugin_inputs.ex`, `policy_assignment_planner.ex`, `plugin_input_payload_builder.ex`
  - `elixir/serviceradar_core/lib/serviceradar/credentials/plugin_assignment_materializer.ex`, `plugin_credential_rule_reconcile_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/camera/inventory_ingestor.ex`
  - `elixir/serviceradar_core/lib/serviceradar/event_writer/` (config, pipeline, new MQTT Axis processor)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/device_live/index_csv_import.ex`, `camera_live/index.ex`, `settings/network_credential_rules_live.ex`, `controllers/api/`
  - `js/cli/src/` (`@carverauto/serviceradar-cli` `devices import` command)
  - `helm/serviceradar/templates/nats.yaml`, `helm/serviceradar/values.yaml`, and edge NATS leaf config templates
