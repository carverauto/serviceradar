## Scope

Use the [OpenConfig gNMI service definition](https://github.com/openconfig/gnmi/blob/master/proto/gnmi/gnmi.proto),
[OpenConfig gRPC tunnel specification](https://github.com/openconfig/grpctunnel),
and [gNMI protocol specification](https://github.com/openconfig/reference/tree/master/rpc/gnmi).
Pin proto and extension imports by revision and digest for Cargo and Bazel.

```
Core (Elixir) -- KV serviceradar-gnmi-desired (+ hub->leaf JS mirror) --> NATS
Core (Elixir) <-- serviceradar.control.gnmi.credentials.redeem (RAM only) <-- Collector
Collector HA  <-- KV gnmi_block_leases (local JS domain, 000..127 CAS)  --> Collector HA
Device (dial-in TLS/h2 OR dial-out grpctunnel mTLS)
       --> worker-local borrowed view --> compiled metric_mappings
       --> MetricBatch (metrics.v1.bNNN.gnmi.*) / OCSF KeyValueList (events.ocsf.gnmi.v1)
       --> rust/jetstream-push --> rust/telemetry-writer --> StarRocks / CNPG --> SRQL / API / UI
```

All collection, normalization, publication, and writer work runs in Rust.
NATS JetStream KV is the default control and coordination plane: there is no
ZooKeeper dependency and no direct collector-to-Core or collector-to-CNPG
database path, so collectors behind an edge NATS Leaf operate identically to
hub-connected collectors.

This change covers read-only streaming gNMI collection (dial-in and
`grpctunnel` dial-out), AI Fabric / GPU Cluster preset profiles (RoCEv2 QoS,
Optics DOM, WJH/link-flap OCSF reshaping), two-stage zero-touch discovery
(passive DPI `gnmi.candidate` + unary `Capabilities` probe), OCSF v1.7.0 +
OTel schema alignment, and the API-first 3-step profile and `Device details >
Interfaces` UI. Interactive CLI `Set`/`Get`/`GetSet`, `ONCE`/`POLL` RPC modes,
arbitrary YANG tooling, Nokia SR OS dial-out, and external non-JetStream sinks
remain deferred to [add-gnmic-feature-parity](../add-gnmic-feature-parity/proposal.md).
Raw telemetry forwarding (`metrics.>`, `events.>`) remains denied on core-NATS
leaf links.

## 1. NATS KV Desired-State, Zero-Secret Grants, and Edge Leaf Enrollment

### 1.1 API-First Control Plane
Expose gNMI profile CRUD, target reconciliation, disable, unary capability
probing, and redacted status through a shared Elixir domain service and
authenticated RBAC-protected HTTP/JSON API before any LiveView calls it.
Register narrow scopes (`gnmi.manage`, and `devices.view` / `gnmi.probe` for
capability probes) in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive
and negative tests. Keep `formal/dire` identity resolution untouched.

### 1.2 Desired-State Bucket (`serviceradar-gnmi-desired`)
Core compiles enabled profile assignments into NATS JetStream KV bucket
`serviceradar-gnmi-desired` (stream `KV_serviceradar-gnmi-desired`), configured
to match `ServiceRadar.Observability.Zen.RuleBucket`:
- `storage: :file`, `retention: :limits`, `discard: :new`, `max_msgs_per_subject: 1`,
  `allow_direct: true`, `allow_rollup_hdrs: true`, `deny_delete: true`,
  `max_age: 0`, `duplicate_window: 120_000_000_000`.
- Env overrides: `SERVICERADAR_JS_KV_SERVICERADAR_GNMI_DESIRED_MAX_BYTES`
  (default `4_194_304`) and `SERVICERADAR_JS_KV_SERVICERADAR_GNMI_DESIRED_REPLICAS`
  (default `1`).
- Key schema:
  - `pool.<pool_id>.target.<b64url(device_uid)>` using unpadded URL-safe base64
    (`URL_SAFE_NO_PAD`) so `device_uid` strings containing `:` or `.` (e.g.,
    `sr:synthetic-router-01`) map safely to NATS subjects.
  - `pool.<pool_id>.meta` for pool-wide defaults (`hub` vs `edge_site_id` mode,
    dial-out listener settings).

Synthetic desired-target payload (`serviceradar.gnmi.desired_target.v1`):

```json
{
  "schema": "serviceradar.gnmi.desired_target.v1",
  "revision": 42,
  "pool_id": "pool-core-01",
  "partition_id": "default",
  "device_uid": "sr:synthetic-router-01",
  "connection_mode": "dial_in",
  "endpoint": "192.0.2.10:6030",
  "server_name": "router-01.example.com",
  "tunnel_target_id": null,
  "tls": {
    "mode": "verified_tls",
    "ca_pem_ref": "platform-trust-roots",
    "require_alpn_h2": true
  },
  "profile": {
    "profile_id": "01900000-0000-7000-8000-000000000001",
    "name": "AI Fabric Spectrum-X",
    "preset": "spectrum_x_roce",
    "subscriptions": [
      {
        "path": "/interfaces/interface[name=*]/state/counters",
        "mode": "SAMPLE",
        "sample_interval_ns": 10000000000,
        "heartbeat_interval_ns": 60000000000
      },
      {
        "path": "/interfaces/interface[name=*]/state/oper-status",
        "mode": "ON_CHANGE",
        "sample_interval_ns": 0,
        "heartbeat_interval_ns": 60000000000
      },
      {
        "path": "/qos/interfaces/interface[interface-id=*]/state",
        "mode": "SAMPLE",
        "sample_interval_ns": 10000000000,
        "heartbeat_interval_ns": 60000000000
      },
      {
        "path": "/components/component[name=*]/transceiver/state",
        "mode": "SAMPLE",
        "sample_interval_ns": 30000000000,
        "heartbeat_interval_ns": 120000000000
      }
    ],
    "metric_mappings": [
      {
        "gnmi_path_pattern": "/interfaces/interface/state/counters/in-octets",
        "metric_name": "gnmi.interface.in_octets",
        "kind": "sum_cumulative",
        "unit": "By",
        "signal": "metric"
      },
      {
        "gnmi_path_pattern": "/interfaces/interface/state/oper-status",
        "event_kind": "interface_oper_status",
        "signal": "ocsf_event"
      }
    ],
    "max_in_flight": 4
  },
  "block_id": 17,
  "enabled": true,
  "credential_grant": {
    "grant_id": "01900000-0000-7000-8000-000000000002",
    "secret_ref": "cred:synthetic-gnmi-01",
    "purpose": "gnmi_subscribe",
    "expires_at": "2026-12-29T04:30:00Z",
    "redeem_subject": "serviceradar.control.gnmi.credentials.redeem"
  }
}
```

### 1.3 Scoped Expiring Credential Grants and Proactive Renewal
Use a native `"gnmi"` credential descriptor in encrypted
`platform.network_credential_secrets` with `network_credential_rules`,
`CredentialBrokerGrant` (`consumer_kind: :gnmi`, `purpose: "gnmi_subscribe"`),
`CredentialUsage`, and `GuardCredentialDestroy`. Desired-state KV payloads
never carry raw passwords, tokens, or private keys.

A collector owning a target's block redeems `grant_id` into RAM only via NATS
request-reply on `serviceradar.control.gnmi.credentials.redeem` (authenticated
by collector `component_id`, `grant_id`, `device_uid`, and `endpoint`) or
authenticated mTLS Core HTTP `POST /api/edge/gnmi/credentials/redeem`. Core
proactively renews active grants and publishes a new KV revision when remaining
TTL reaches `<= 50%`, allowing the collector to re-redeem in RAM without
dropping healthy gNMI streams. Actual expiry, revocation, or secret rotation
tears down the session, stops publishes, and zeroizes in-memory secrets.

### 1.4 Edge Leaf Mirroring and Enrollment
- **Registration & Permissions**: Add `"gnmi-collector"` to `ManagedComponent`
  (requiring `host_agent_id` in `:enroll`), `:gnmi` to `CollectorPackage.collector_type`,
  `"gnmi"` -> `"gnmi-collector"` in `ManagedComponentRegistration.service_for/1`,
  and `:gnmi` to `CredentialBrokerGrant.consumer_kind`.
- **Edge Leaf Durability**: `NatsLeafConfigGenerator` / leaf provisioning creates
  a local JetStream mirror stream for `KV_serviceradar-gnmi-desired` sourced
  from `$JS.hub.API` on the leaf's `edge_<site_id>` JetStream domain so edge
  collectors continue reading desired targets across WAN disconnects.
  `KV_gnmi_block_leases` lives in the collector's **local** JetStream domain
  (`$JS.API` on hub, `$JS.edge_<site_id>.API` on leaf) so HA lease coordination
  never depends on WAN round-trips.
- **CLI Enrollment**: `serviceradar-cli` / `srctl` (`nats-collector-creds`,
  `edge package`, `enroll`) enrolls a single collector or ReplicaSet/HA pair into
  a `pool_id` pointed at `local-leaf` or `hub`.
- **Scoped NATS ACLs**: `ManagedComponentNatsPermissions` grants `"gnmi-collector"`
  only:
  - Publish `metrics.v1.b*.gnmi.>` (`metrics` stream) and `events.ocsf.gnmi.>` /
    `events.v1.b*.ocsf.gnmi` (`events` stream), plus stream info requests.
  - Read/watch `KV_serviceradar-gnmi-desired` (`STREAM.INFO`, `DIRECT.GET`,
    `CONSUMER.CREATE`, `CONSUMER.DELETE`, `$JS.FC.KV_serviceradar-gnmi-desired.>`).
  - Read/write/CAS `KV_gnmi_block_leases` (`STREAM.INFO`, `DIRECT.GET`,
    `CONSUMER.CREATE`, `CONSUMER.DELETE`, `$JS.FC.KV_gnmi_block_leases.>`,
    `$KV.gnmi_block_leases.>`).
  - Request on `serviceradar.control.gnmi.credentials.redeem`, subscribe on
    `serviceradar.control.gnmi.probe.<pool_id>` and `_INBOX.>`.
  - Core-NATS leaf allowlists admit `KV_serviceradar-gnmi-desired` mirror
    subjects and `serviceradar.control.>` while keeping `metrics.>` and
    `events.>` denied.

## 2. NATS KV 128-Block Fenced Leases and Deterministic Core Ownership

### 2.1 Pool HA Coordination (`gnmi_block_leases`)
Collector ReplicaSets and HA pairs coordinate without ZooKeeper by reusing the
exact fenced-lease model from `rust/jetstream-pull/src/lease.rs`
(`KvBlockLeaseClient`, `BlockLeaseRecord`, `BlockLease`, `FencingGuard`) and
`rust/telemetry-writer/src/worker/core_worker/leases/balance.rs`:
- **Bucket**: `gnmi_block_leases` (stream `KV_gnmi_block_leases` in the
  collector's local JetStream domain).
- **Partition Hash**: `serviceradar_telemetry_proto::partition::block_for_key(device_uid) -> 0..127`
  (`BLOCK_COUNT = 128`).
- **Keys**: `pool.<pool_id>.block.000..127` (`BlockLeaseRecord` with `block_id`,
  `owner_id`, `fencing_token`, `acquired_at_unix_ms`, `expires_at_unix_ms`,
  `handoff_requested`) and `pool.<pool_id>.presence.<replica_id>`
  (`[expiry_unix_ms: u64 BE][block_mask: u128 BE]`).
- **CAS & Handoff**: Strictly monotonic `fencing_token` via KV revision CAS;
  deterministic `balance(active_replicas, 128)` over `u128` masks. Planned
  rebalance or shutdown stops dial-in and dial-out tunnel sessions for released
  blocks, flushes or cancels pending `jetstream_push` tickets, sets
  `handoff_requested: true` via CAS (`release_handoff`), and zeroizes RAM
  credentials before the peer acquires the block.

### 2.2 Per-Core Sans-I/O Workers
Within each collector process, a Rust sans-I/O step function takes monotonic
time, observation wall time, generation, and bounded inputs (KV revisions,
connection outcomes, response frames, deadlines, publish credit, `PubAck`
results) and returns bounded commands (dial, `Capabilities`, `Subscribe`, read
credit, batch handoff, close, timers). Use one OS thread and `current_thread`
Tokio runtime + `LocalSet` per assigned CPU, with one `jetstream_push::Publisher`
per worker thread. Assign leased targets deterministically across local
workers by `device_uid` with zero shared mutable target map, cross-core sample
queue, or central publisher.

## 3. Dial-In, Dial-Out (`grpctunnel`), and Two-Stage Zero-Touch Discovery

### 3.1 Dial-In and Dial-Out (`gnmidialout` over `grpctunnel` mTLS)
- **Dial-In (`connection_mode: "dial_in"`)**: Collector dials target endpoints
  over portable TCP + verified TLS (`rustls` + AWS-LC, negotiated ALPN `h2`),
  checks `Capabilities` for `PROTO` and profile models, and opens read-only
  gNMI `STREAM` `Subscribe` requests with mixed `SAMPLE` (counters, QoS,
  optics) and `ON_CHANGE` (link `oper-status`, BGP state, WJH drop events).
  Quiet synchronized `ON_CHANGE` subscriptions without heartbeats remain valid.
- **Dial-Out (`connection_mode: "dial_out_grpctunnel"`)**: Collector runs an
  mTLS `grpctunnel` listener (`--dialout-listen-addr`). When a switch registers
  `tunnel_target_id`, the collector authenticates the switch client certificate,
  resolves `device_uid` from `serviceradar-gnmi-desired`, and verifies **this
  replica holds `block_for_key(device_uid)`** in `gnmi_block_leases`. If a peer
  replica owns the block lease, the listener rejects/closes the tunnel session
  cleanly (`Unavailable`) so the switch connects to the lease owner; otherwise
  it opens the reverse gNMI `Subscribe` RPC over the tunnel stream.

### 3.2 Two-Stage Zero-Touch Discovery
1. **Stage 1 -- Passive DPI `gnmi.candidate` (`rust/netprobe` + Core)**:
   `rust/netprobe` adds `gnmi_tls_alpn_h2` in `dpi.rs` / `ja4.rs` matching TCP
   flows where `destination_port` or `source_port` is in `{6030, 9339, 57400, 50051}`
   AND `parse_tls_client_hello` observes `EXT_ALPN` (`0x0010`) with
   `alpn_first_value == Some(b"h2")`. Cleartext HTTP/2 prefaces do not match.
   `gnmi_tls_alpn_h2` returns confidence `0.97` (`> 0.95` so `tls_sni` never
   shadows it) and emits a privacy-minimal `DpiEvent` (`protocol: "gnmi.candidate"`,
   `dissector_id: "gnmi_tls_alpn_h2"`, no raw SNI strings). Core
   `discovery/decoders/dpi.ex` stores `:enrichment_only` metadata
   (`dpi.gnmi.candidate`) without altering DIRE identity resolution and publishes
   an OCSF v1.7.0 Network Activity event (`category_uid: 4`, `class_uid: 4001`,
   `activity_id: 99`, `type_uid: 400199`, `log_provider: "netprobe-dpi"`) with
   IP (`2`) and Port (`8`) observables.
2. **Stage 2 -- Targeted Unary `Capabilities` Probe**:
   `rust/gnmi-collector` exposes `pub async fn probe_capabilities(...) -> Result<CapabilitiesReport>`,
   `--probe-capabilities <host:port>`, and NATS request-reply handler
   `serviceradar.control.gnmi.probe.<pool_id>`, emitting the single binary
   OCSF v1.7.0 Scan Activity event strictly under Application Activity
   (`category_uid: 6`, `class_uid: 6007`, `activity_id: 1|2|6`,
   `log_provider: "gnmi-capabilities"`) on `events.ocsf.gnmi.v1` for each
   completed probe result. Core/Web-NG exposes RBAC
   `POST /api/v1/gnmi/capabilities/probe`, caching and returning
   `{supported, has_proto, openconfig_interfaces_supported, supported_models, gnmi_version, latency_ms, error_code, error_detail}`
   for valid collector replies without emitting a second scan event while
   retaining its own Scan Activity error reporting for probe transport
   failures.

## 4. Profile-Driven Metrics, AI Fabric Presets, and OCSF v1.7.0 Alignment

### 4.1 Compiled `metric_mappings` and Presets
Upgrade `rust/gnmi-collector/src/{batch,batch_wire,projection}.rs` (replacing
the hardcoded 3-prefix limit and `MAX_BATCH_BYTES = 1024`) to support compiled
profile `metric_mappings`, string/enum decoding for `ON_CHANGE` transitions and
NVIDIA Cumulus/NVOS What Just Happened (WJH) drops, and configurable batch
flush ceilings. Built-in presets cover standard OpenConfig interfaces as well
as **AI Fabric / GPU Cluster** presets (Spectrum-X / Cumulus Linux / NVOS /
Arista / SONiC):

| Family | OpenConfig / Vendor Path | Metric / Event Name | Semantics & UCUM Unit |
| --- | --- | --- | --- |
| Interface Counters | `/interfaces/interface[name=*]/state/counters/{in,out}-octets` | `gnmi.interface.{in,out}_octets` | `Sum` cumulative `uint64`, `"By"` |
| Interface Errors | `/interfaces/interface[name=*]/state/counters/{in,out}-errors`, `{in,out}-discards`, `in-fcs-errors` | `gnmi.interface.{in,out}_errors`, `gnmi.interface.{in,out}_discards`, `gnmi.interface.fcs_errors` | `Sum` cumulative `uint64`, `"1"` |
| Interface Gauge | `/interfaces/interface[name=*]/state/mtu` | `gnmi.interface.mtu` | `Gauge`, `"By"` |
| RoCEv2 / Lossless QoS | `/qos/interfaces/interface[interface-id=*]/state/...` | `gnmi.qos.ecn_marked`, `gnmi.qos.pfc_{rx,tx}`, `gnmi.qos.cnp_{rx,tx}`, `gnmi.qos.queue_drops` | `Sum` cumulative `uint64`, `"1"` (`interface`, optional `queue`/`traffic_class`) |
| RoCEv2 Buffer | `/qos/interfaces/interface[interface-id=*]/state/...` | `gnmi.qos.buffer_watermark` | `Gauge`, `"By"` |
| Optics / DOM | `/components/component[name=*]/transceiver/state/...` | `gnmi.transceiver.{tx,rx}_power` (`"dBm"`), `temperature` (`"Cel"`), `voltage` (`"V"`), `pre_fec_ber` (`"1"`), `post_fec_uncorrectable` (`Sum`, `"1"`) | `Gauge`/`Sum`, attribute `component`/`interface` |
| Self-Telemetry | collector worker local stats | `gnmi.collector.{active_sessions,publish_queue_depth}` (`Gauge`, `"1"`), `{reconnects,dropped_points,gap_events}` (`Sum`, `"1"`), `puback_latency_ns` (`Gauge`, `"ns"`) | `Gauge`/`Sum` |

Preserve slash-containing interface and component names verbatim
(`"Ethernet1/1"`, `"port/1"`). Reject empty, wildcard (`"*"`), control-char, or
trim-changing names without trimming, truncating, or collapsing series keys.
Record `raw_value` decimal strings for `UINT64` counters and observed device
nanosecond timestamps. Handle deletes by invalidating cached state without
writing zeros, and reject invalid atomic groups as a whole.

### 4.2 OCSF v1.7.0 Event Alignment
High-frequency counters and gauges stay in binary `serviceradar.metric.v1.MetricBatch`.

Publish one OCSF v1.7.0 event per message on `events.ocsf.gnmi.v1`. Use the
same OTLP `common.v1.KeyValueList` protobuf as other binary collector events
while keeping gNMI's existing subjects and grants. Write typed values into
a reusable buffer. Sort keys by UTF-8 bytes at every map level, reject
duplicate or empty keys, preserve array order and keep unsigned counters
above the signed 64-bit range as exact decimal strings. Omit OTLP export
headers so the router selects the field-list decoder.

Use the event's UUIDv7 as `Nats-Msg-Id` and set `Nats-Expected-Stream`.
A NATS flush can complete before the store accepts the record. Count
delivery only on a matching JetStream PubAck, including the configured
domain when present. Bound outstanding bytes, messages and wait time.
Keep lease renewal and the metrics path responsive while awaiting acks.
Retry transient failures within a bound using the same bytes and ID.
Surface refusal or exhaustion and keep the probe result distinct from
event delivery. Core caches valid replies without emitting a second scan.
It retains its own transport failure and passive DPI events.

The Rust writer selects the binary projection by subject before any JSON
decoder. It handles the direct route, `events.v1.bNNN.ocsf.gnmi` and that
route's internal normalized name `events.ocsf.gnmi`. The last name does
not grant a new publish permission. Project typed fields in the existing
single pass and keep rule evaluation and storage semantics unchanged.
Probe requests and replies remain JSON. Other control messages keep their
existing format.

- Required OCSF fields (`rust/telemetry-writer/src/transforms/events/ocsf.rs`):
  UUIDv7 `id`, `time`, non-zero `class_uid`, `category_uid`, `activity_id`,
  `type_uid = class_uid * 100 + activity_id`, `severity_id`, `severity`,
  `status_id`, `status`, `metadata.version = "1.7.0"`, `device`, `observables`,
  `log_name`, `log_provider`.
- **Event Mapping**:
  - Collector lifecycle, auth/TLS fault, and telemetry gap events: **Event Log
    Activity** (`category_uid: 1`, `class_uid: 1008`, `activity_id: 1|3`,
    `log_provider: "gnmi-collector"`).
  - Hardware drop / WJH notifications and `ON_CHANGE` link `oper-status` or
    BGP state transitions: **Network Activity** (`category_uid: 4`,
    `class_uid: 4001`, `activity_id: 2|3|4|6`) or **Event Log Activity**
    (`1008`) carrying interface/device/IP/port observables and `unmapped` drop/state
    details.
  - Unary `Capabilities` discovery probes: **Scan Activity** strictly under
    Application Activity (`category_uid: 6`, `class_uid: 6007`,
    `activity_id: 1|2|6`, `log_provider: "gnmi-capabilities"`).
  - Passive DPI `gnmi.candidate` detections: **Network Activity**
    (`category_uid: 4`, `class_uid: 4001`, `activity_id: 99`, `type_uid: 400199`,
    `log_provider: "netprobe-dpi"`).

## 5. Publish with Bounded Credit (`jetstream-push`) and Writer Validation

Publish single-target, single-revision binary `MetricBatch` payloads via
worker-local `rust/jetstream-push` on `metrics.v1.bNNN.gnmi.<partition>.<collector>.<device>`
(`NNN = block_for_key(device_uid)`), setting `Nats-Msg-Id` to an opaque unique
`ingress_id` and `Nats-Expected-Stream` to the configured metrics stream.
Flush on count, byte ceiling, or idle age, bounded within broker ceilings.
Pause target read admission at high water without starving timers, `PubAck`s,
or other targets, and count delivery only on matching `PubAck`.

`rust/telemetry-writer` consumes `metrics.v1.bNNN.gnmi.*` via the sharded
`METRICS` binding (`rust/telemetry-writer/src/worker/routing.rs`) and routes
`events.ocsf.gnmi.v1` / `events.v1.bNNN.ocsf.gnmi` via the `EVENTS` binding.
`rust/telemetry-writer/src/transforms/metrics/gnmi.rs` validates physical route
attribution, block, schema, UCUM units, and profile families (`gnmi.interface.*`,
`gnmi.qos.*`, `gnmi.transceiver.*`, `gnmi.collector.*`), rejecting conflicts,
forged routes, or trim-changing keys to dead-letter. StarRocks is the exclusive
telemetry store when enabled; CNPG is the complete fallback otherwise.

## 6. Portable TCP transport and io_uring qualification outcome

The collector uses portable TCP only through `tonic::transport::Endpoint::connect`
on Tokio's portable readiness I/O, with `TCP_NODELAY`, rustls using AWS-LC,
verified TLS server name and trust roots, negotiated HTTP/2 ALPN, bounded
HTTP/2 connection and stream flow-control windows, and explicit connect/setup
and publish deadlines. There is no multi-backend transport abstraction,
operator-facing backend override, or privileged container/kernel policy
requirement.

A paired Linux ARM64 comparison prototype that evaluated a worker-owned
`io_uring` socket adapter against portable TCP under identical synthetic
TLS, gRPC, borrowed projection and real JetStream PubAck load failed both
the CPU/point and tail-latency qualification gates (which required at least
10% lower median CPU/point at matched throughput with no more than 5% p99
regression). Consequently, `io_uring` was rejected and removed from the
collector, and portable TCP is the sole transport across platforms.

Longshore's buffer-ownership rule still applies at the gRPC message and
`MetricBatch` boundary: borrow complete deframed protobuf slices, encode
directly into reserved worker-local storage, and require zero steady-state
heap allocations in the warmed borrowed mapping loop.

Verify borrowed protobuf projection and `MetricBatch` encoding with Hegel
property tests against an independent generated-prost oracle and Criterion
benchmarks over synthetic inputs constructed outside timing loops, alongside
counting-allocator zero-allocation checks and real JetStream integration tests.

## 7. API-First Three-Step Profile UI, SRQL, and Interface Charts

1. **Step 1 -- Credentials**: Native `"gnmi"` credential descriptor in
   `platform.network_credential_secrets` and `network_credential_rules`.
2. **Step 2 -- gNMI Profile (`/settings/networks/gnmi`)**: Backed by
   `/api/admin/gnmi-profiles*` (`NarrowScopes` `"gnmi.manage"`), offering SRQL/tag
   target selector, connection mode (`dial_in` / `dial_out_grpctunnel`), AI
   Fabric / GPU Cluster presets (`spectrum_x_roce`, etc.), metric checkboxes,
   custom `metric_mappings`, mixed `SAMPLE`/`ON_CHANGE` intervals, and port.
3. **Step 3 -- Device Details > Interfaces**: Backed by `in:gnmi_metrics` (and
   aliases `gnmi_metric`, `gnmi`) and `in:timeseries_metrics metric_type:gnmi`
   in `rust/srql` and `ServiceRadarWebNGWeb.SRQL.Catalog`, plus
   `POST /api/v1/gnmi/capabilities/probe`.
   - `InterfaceLive.MetricsQuery` matches device-scoped `tags.interface`
     verbatim (`"Ethernet1/1"`, `"port/1"`) without inventing `if_index` or
     double-counting SNMP.
   - `rust/srql/src/query/counter_rate.rs` derives bps at query time from
     cumulative `uint64` deltas over positive elapsed device time and **returns
     `NULL` whenever `value < previous_value`** or across gaps, reconnect
     markers, or source switches.
   - Renders `:gnmi` and `"gNMI Candidate"` badges, interface/QoS/optics charts,
     and one-click `Test Capabilities`.

## 8. Reproducible synthetic capacity validation

A short synthetic loopback fast-path benchmark on `1` single collector worker
core + `1` TCP NATS socket measured `2,048` synthetic devices x `48` ports =
`98,304 pts/sec` (`473.5 ms` median latency, `73.5 B/pt`, `0` late bursts, `0`
reorders). That measurement is explicitly scoped as a **short synthetic
loopback measurement** of the collector + JetStream fast path and is NOT a
substitute for dedicated multi-node production capacity validation.

Before publishing production sizing guidance, measure capacity with
published, reproducible synthetic workloads rather than private or live
system data. Size offered load as
`points/s = devices * interfaces * sampled leaves / period`, plus an explicit
burst, RoCEv2 QoS, optics, and `ON_CHANGE` allowance.

Scale measurements in isolated stages so each bottleneck is observable on its own:
1. Measure devices per worker and per independent collector process (dial-in and `grpctunnel` dial-out).
2. Measure independent collectors and HA lease pairs per JetStream deployment (hub and edge leaf mirror) under real `PubAck`, configured batch size, file storage, and replication.
3. Isolate the telemetry writer, StarRocks warehouse, CNPG fallback, and concurrent SRQL graph load separately.

Report sustained throughput, p99 end-to-end latency, drops, consumer lag and
backlog, catch-up time across outage and recovery, storage growth, retention,
compaction impact, and concurrent query latency. Define working capacity as
the largest repeated run with zero loss and no growing lag within a stated
latency budget. Keep JetStream-first ingestion and the exclusive telemetry
backend (StarRocks when enabled, CNPG otherwise).

## 9. Rollout and rollback

Stop gNMI event publishers and keep the current writer running until no
gNMI event deliveries remain pending or unacknowledged on the leaves or
at the hub. The new writer cannot decode legacy JSON on these routes.
Switch the writer and deploy Core's probe-ownership update before restarting
the matching collector. For rollback, repeat the drain with the binary
writer before reverting the writer, collector and Core together.

Verify OCSF ingestion and the scoped NATS KV and leaf permissions before
enrollment. Enroll one pool (`hub` or `local-leaf`), verify `serviceradar-gnmi-desired`
projection and `gnmi_block_leases` acquisition, confirm fresh target-specific
rows and OCSF events through SRQL and the active store, then expand. Disable
assignments, drain confirmed work, release block leases, revoke grants, and
tear down the pool before removing the collector. No schema rollback is
required.
