## Context

Customers deploying ServiceRadar for physical security and industrial video operate fleets of up to 8,000+ AXIS cameras with 24/7 continuous NVR recording and real-time event alerting.

A critical architectural fact separates the two planes of this workload:

- **Continuous video data plane (already native)**: Live streaming and 24/7 NVR recording do NOT traverse Wasm. The Go edge agent runs native `camera_relay_rtsp` goroutines per active stream and streams RTP/H.264/H.265 media over gRPC to `serviceradar-nvr` (Elixir Membrane CMAF -> disk spool -> object store). At 2-4 Mbps per camera, 8,000 continuous streams consume 16-32 Gbps (~170-350 TB/day), which physically shards across ~30-80 edge agents / site nodes (~100-250 cameras per recording agent), or larger regional discovery nodes (500-2,000 cameras/agent).
- **Vendor control and event plane (Wasm + JetStream)**: Wasm only translates vendor protocols (VAPIX inventory, stream profile discovery, one-shot `resolve_camera_source`, and event ingestion). Today, Wasm hits three host-imposed limits:
  1. `PluginAssignmentMaterializer` defaults `chunk_size` to `100` and `PluginInputs` caps `@max_items_per_input` at `500` and `@hard_limit_bytes` at `1 MB`.
  2. `go/pkg/agent/plugin_runtime.go` caps `pluginMaxPayloadBytes` at `2 MB` across `ParamsJSON`, `http_request`, and `submit_result`.
  3. TinyGo WASI guest execution is single-threaded with blocking synchronous `http_request` host calls (~0.4-0.5s/camera -> ~55-65 minutes sequentially for 8,000 cameras).

Rewriting the guest plugin in Rust (`wasm32-wasip1`) does not solve (2) or (3): >98% of wall-clock time is network RTT and TLS handshake latency across synchronous host calls inside Wazero. All real throughput leverage lives in the Go host runtime ABI and in moving high-fanout camera events onto push-based NATS MQTT.

## Goals / Non-Goals

- **Goals**:
  - Keep vendor camera adapters sandboxed in Wasm without creating bespoke native Go add-ons per vendor.
  - Enable a single Wasm fleet assignment to sweep 500-2,000+ cameras in seconds via bounded Go host HTTP concurrency (~100 workers -> ~250 cameras/sec -> ~8s for 2,000 cameras, ~32s for 8,000 cameras).
  - Eliminate the 2 MB `submit_result` ceiling for camera inventory discovery via streaming descriptor batches.
  - Eliminate the 100/500 target assignment explosion via paginated target delivery and recording-aware agent sharding.
  - Support both **pull** (`pull_websocket`) and **push** (`mqtt_push`) event modes for AXIS cameras, using NATS Server's built-in MQTT 3.1.1 listener bridged directly into JetStream and EventWriter.
  - Preserve full backward compatibility for existing single-camera and small multi-camera Wasm plugins.
- **Non-Goals**:
  - Rewriting `axis-camera` into a native Go add-on or Rust Wasm module.
  - Routing live RTSP/H.264 video frames through Wasm or MQTT.
  - Introducing a separate standalone MQTT broker (e.g., Mosquitto or EMQX) when `nats-server` already runs in-cluster and on edge leaf nodes.

## Decisions

### Decision 1: Keep Vendor Dialects in Wasm; Upgrade the Go Host ABI
Instead of building vendor-specific native Go collectors (which erode sandbox isolation and force core agent releases per vendor API quirk), we extend the generic Wasm host ABI in `go/pkg/agent` so every fleet-oriented Wasm plugin (AXIS, UniFi, ONVIF, future device integrations) inherits high-fanout performance.

### Decision 2: Bounded Host-Side `http_request_batch` ABI
Add an opt-in capability `http_request_batch` backed by a host function in `go/pkg/agent/plugin_runtime_http.go`:
- The guest submits an array of standard `httpRequestPayload` objects (bounded per call, e.g., up to 128 requests per batch) plus an optional `max_concurrency` hint clamped by the host's configured ceiling (default 32, configurable up to 128 per assignment).
- The Go host executes the batch using a bounded goroutine worker pool over a shared keep-alive `http.Transport`, applying the exact same allowlist (domain/CIDR/port), TLS trust policy, response size limit, timeout, and host-side credential-broker injection to every individual item in the batch.
- Results are returned in input index order with per-item status/error so one unreachable camera never aborts the batch.
- Memory safety: each batch response stays under `pluginMaxPayloadBytes` (or truncates/rejects individual oversized bodies per existing `plugin_runtime_http_body_policy.go`), allowing the guest to loop over chunks of 50-100 cameras at constant memory.

### Decision 3: Streaming Camera Descriptor Emission (`emit_inventory_batch`)
Reuse the durable edge-spool / JetStream transport architecture already built for `emit_telemetry` (`go/pkg/agent/plugin_runtime_telemetry.go` + `push_loop_plugin_signals.go`):
- Add a capability `emit_inventory_batch` (or typed inventory descriptor record kind on the streaming lane) allowing a plugin to flush batches of 25-100 `CameraDescriptor` records mid-run.
- Host stamps authoritative provenance (`assignment_id`, `plugin_id`, `agent_id`, `generation`) on every batch before spooling, preserving the design D3/D8 invariants from `resolve-camera-stream-sources-at-edge` (no stream credentials or secret-bearing paths ever reach Core inventory).
- `submit_result` then carries only a lightweight fleet summary (`status`, counts, partial failure digest, widgets) well under 64 KB.
- Existing plugins that return `camera_descriptors` inside `submit_result` continue working unchanged.

### Decision 4: Paginated Target Inputs and Recording-Aware Sharding
Replace the rigid `chunk_size=100` / `@max_items_per_input=500` wall with two complementary mechanisms:
- **Control-plane sharding**: When multiple edge agents cover a site or partition, `PolicyAssignmentPlanner` assigns cameras with affinity to the edge agent that owns their recording/relay subnet (consistent hashing or explicit site/agent scope), naturally matching the ~100-500 cameras/agent video bandwidth topology.
- **Host-side target pagination (`get_target_page`)**: When a single agent assignment owns more than one page of targets (e.g., 500-2,000+ cameras), the control plane delivers target pages (or the agent stores the target manifest outside Wasm linear memory) and exposes a `get_target_page(cursor, limit)` host function. The guest iterates page by page without loading a >1 MB `ParamsJSON` blob into Wasm memory at once.

### Decision 5: Native NATS MQTT Listener for Push Camera Events
Leverage `nats-server`'s native MQTT 3.1.1 protocol support (`mqtt {}` block, requires JetStream which ServiceRadar already enables):
- **Topology**:
  - Edge deployments with a NATS leaf node enable `mqtt { port: 8883, tls { ... } }` locally so cameras on private LANs publish over TLS to the local site leaf node without needing internet egress; the leaf node forwards matched subjects over its mTLS leaf connection to the hub JetStream cluster.
  - Direct-to-hub deployments can also enable the `mqtt {}` listener in `helm/serviceradar/templates/nats.yaml` (disabled by default; opt-in via `nats.mqtt.enabled: true`).
- **Subject mapping**: NATS automatically maps MQTT topics `/` to NATS subjects `.`. Cameras publish to `mqtt/events/axis/<site_id>/<camera_id>/<topic>` -> NATS subject `mqtt.events.axis.<site_id>.<camera_id>.<topic>`.
- **Security & isolation**:
  - Plaintext MQTT (port 1883) is disabled by default; TLS (port 8883) is required unless an operator explicitly opts into insecure lab mode.
  - Camera MQTT clients authenticate by default via scoped username/password MQTT credentials over TLS managed through the unified CNPG credential model (never hardcoded Helm secrets), with **mTLS client certificates as an opt-in high-assurance mode** (mapped through ServiceRadar's existing NATS certificate authorization callout).
  - Camera MQTT identities are bound to a restricted publish-only permission set (`publish.allow: ["mqtt.events.axis.<site_id>.>"]`, `subscribe.deny: [">"]`) so a compromised camera cannot read any NATS traffic or inject into control/telemetry/alert subjects.
  - Raw camera publishes land on the dedicated `mqtt.events.axis.<site_id>.<camera_id>.>` ingress prefix rather than `events.>`, ensuring raw vendor JSON never collides with pre-normalized OCSF streams.
  - NATS `max_payload` and per-stream `max_msgs_per_subject` / `max_bytes` limits bound blast radius against a chatty or misconfigured camera.
- **EventWriter normalization**:
  - A JetStream stream (e.g. `MQTT_EVENTS` capturing `mqtt.events.>`) feeds a new EventWriter processor `ServiceRadar.EventWriter.Processors.AxisMqttEvents` (matching `mqtt.events.axis.>`).
  - The processor parses AXIS OS MQTT JSON payloads (`topic`, `timestamp`, `serial`, `message.source`, `message.data`), maps them into the exact same OCSF Event Log Activity schema (`log_provider: "axis-camera"`, `log_name: "mqtt_events"`) used by the VAPIX WebSocket path, and resolves canonical `device.uid` through `PluginDeviceAttribution` (matching serial/MAC/IP).
  - Downstream storage (StarRocks `events` when enabled, else CNPG `ocsf_events`), alerting, and causal engines work identically for both pull and push events.

### Decision 6: Dual-Mode Event Collection in `axis-camera` (Both Customer-Managed and ServiceRadar-Managed Provisioning)
Add `event_mode` to `axis-camera` configuration:
- `pull_websocket` (default for backward compatibility): Existing VAPIX `/vapix/ws-data-stream` pull path inside Wasm. Ideal for small fleets (1-50 cameras) and isolated labs/VLT cameras that block outbound connections.
- `mqtt_push`: Disables pull WebSocket connections in `run_check`. Supports **both** customer-managed camera MQTT provisioning (e.g., via AXIS Device Manager or customer automation, where ServiceRadar only needs read-only VAPIX credentials and ingests `mqtt.events.axis.>`) AND ServiceRadar-managed declarative VAPIX MQTT client provisioning (`/axis-cgi/mqtt/client.cgi` and `/axis-cgi/mqtt/event.cgi`) when `manage_camera_mqtt_config: true` is enabled, reconciling the camera's MQTT settings toward the site NATS MQTT endpoint and reporting MQTT client connection state (`active` / `disconnected`) in camera health telemetry.
- `disabled`: Inventory and stream resolution only; no event collection.

### Decision 7: Bulk Camera Onboarding Integrated with SRQL Credential Rules
Operators onboarding 10 to 8,000+ cameras should follow the same SRQL-driven workflow used everywhere else in ServiceRadar rather than registering cameras one-by-one:
- **Credential rule first (or alongside import)**: In `/settings/networks/credentials`, operators create reusable CNPG credentials and SRQL-scoped credential rules (for example `in:devices tags.vendor:axis tags.site:site-alpha` or `in:devices ip:192.0.2.0/24`) binding the `axis-camera` consumer.
- **Bulk CSV/JSON camera import**: Extend the existing `DeviceLive.IndexCsvImport` pipeline (and expose a direct "Bulk Import Cameras" flow from `/cameras`, `/devices`, and `/settings/networks/credentials`, plus a matching API/CLI endpoint):
  - Support first-class columns (`ip`, `hostname`, `mac`, `vendor_name`, `model`, `type`, `zone`, `partition`, `tags`, and optional port/metadata fields) with a downloadable camera CSV template.
  - Process large imports (up to 10,000+ rows) via a chunked Oban/background bulk upsert with live progress, dry-run validation, and per-row error reporting instead of timing out inside a LiveView callback.
  - Show a pre-import / post-import **SRQL rule match summary** indicating which credential rules match the imported batch (with a 1-click link to `/settings/networks/credentials` pre-filled with a matching SRQL target query if no rule matches yet).
  - Automatically enqueue `PluginCredentialRuleReconcileWorker` upon import completion so matching SRQL rules immediately materialize assignments onto the right sharded edge agent(s) and start discovery.

## Risks / Trade-offs

- **Risk: Bursting 100 concurrent TLS handshakes against older camera subnets or small switches** -> Mitigation: Make `max_concurrency` bounded and configurable per policy/agent (conservative default of 16-32, tunable up to 128) and stagger initial poll jitter across batches.
- **Risk: NATS MQTT QoS 1 state overhead in JetStream (`$MQTT_*` internal streams)** -> Mitigation: Default AXIS camera MQTT event subscriptions to QoS 0 (at-most-once telemetry/events) or explicitly size JetStream `max_memory_store` / `max_file_store` budgets in `serviceradar.jetstreamBudget` when QoS 1 is enabled.
- **Risk: Compromised camera flooding MQTT events** -> Mitigation: Strict publish-only NATS auth-callout permissions scoped to `mqtt.events.axis.<site_id>.>`, NATS `max_payload` cap (e.g., 64 KB), JetStream stream byte/age limits, and EventWriter per-camera rate/dedupe safeguards.
- **Risk: Camera firmware differences in VAPIX MQTT APIs across AXIS OS 9/10/11/12** -> Mitigation: Treat declarative VAPIX MQTT client provisioning (`manage_camera_mqtt_config`) as opt-in and degrade gracefully if `/axis-cgi/mqtt/client.cgi` returns 404/405, allowing operators to configure camera MQTT externally (e.g., AXIS Device Manager) while ServiceRadar still ingests `mqtt.events.axis.>`.
- **Risk: 8,000-row CSV upload overwhelming LiveView memory or triggering 8,000 individual DB round-trips** -> Mitigation: Stream-parse and chunk bulk device upserts in an Oban job (e.g., 250-500 rows/chunk) and trigger a single coalesced `PluginCredentialRuleReconcileWorker` run after the final chunk commits.

## Migration Plan

1. Ship Phase 1 (`http_request_batch`) and Phase 2 (`emit_inventory_batch`) behind opt-in manifest capabilities; existing plugins continue using `http_request` and `submit_result` unchanged.
2. Ship Phase 3 (`get_target_page` + sharding) with fallback to inline `serviceradar.plugin_inputs.v1` when a plugin does not declare the paginated target capability.
3. Ship Phase 4 (NATS MQTT listener + EventWriter `AxisMqttEvents`) disabled by default (`nats.mqtt.enabled: false`), enabling per-environment rollout without impacting existing NATS clusters.
4. Ship Phase 5 (`axis-camera` dual-mode `event_mode` defaulting to `pull_websocket`), allowing operators to switch sites to `mqtt_push` incrementally.
5. Ship Phase 6 (bulk camera CSV/JSON import + SRQL credential rule preview & auto-reconciliation) as an additive upgrade to `IndexCsvImport`, `/cameras`, and `/settings/networks/credentials`.

## Resolved Design Decisions (Product Owner Confirmed)

1. **MQTT authentication default**: Username/password MQTT credentials over TLS backed by the CNPG credential model by default; mTLS client certificates supported as an opt-in high-assurance mode.
2. **Camera-side MQTT provisioning**: Support both customer-managed provisioning (read-only VAPIX creds work when cameras are provisioned via AXIS Device Manager or customer scripts) and ServiceRadar-managed declarative VAPIX MQTT client provisioning via opt-in `manage_camera_mqtt_config: true`.
3. **JetStream ingress prefix**: Dedicated `mqtt.events.axis.<site>.<camera>.>` ingress prefix normalized by EventWriter into OCSF so raw vendor payloads never collide with `events.>`.
4. **Camera fleet onboarding UX**: Combine SRQL-scoped credential rules at `/settings/networks/credentials` with high-scale bulk camera import (CSV/JSON) and automatic post-import credential-rule reconciliation.
