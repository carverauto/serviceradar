## ADDED Requirements

### Requirement: NATS KV desired-state assignment and zero-secret credential grants
The platform SHALL publish revisioned gNMI target assignments into the NATS JetStream KV bucket `serviceradar-gnmi-desired` without embedding ZooKeeper or direct collector-to-Core/CNPG database dependencies, and without placing raw device secrets in KV payloads.

#### Scenario: Core projects desired target assignment and scoped grant
- **WHEN** Core reconciles an enabled gNMI profile and target assignment through the shared RBAC-protected domain service
- **THEN** Core writes a `serviceradar.gnmi.desired_target.v1` JSON entry at `pool.<pool_id>.target.<b64url(device_uid)>` (using `URL_SAFE_NO_PAD`) and pool defaults at `pool.<pool_id>.meta`
- **AND** the entry carries only scoped `CredentialBrokerGrant` metadata (`grant_id`, `secret_ref`, `purpose`, `expires_at`, `redeem_subject`) with zero raw passwords or private keys in KV

#### Scenario: In-RAM credential redemption and proactive renewal
- **WHEN** a collector replica owning the target's block redeems `grant_id` over `serviceradar.control.gnmi.credentials.redeem` (or authenticated mTLS `POST /api/edge/gnmi/credentials/redeem`)
- **THEN** Core verifies collector `component_id`, `grant_id`, `device_uid`, and `endpoint` before returning credentials into collector RAM only
- **AND** Core proactively renews the grant and publishes a new KV revision when remaining TTL reaches `<= 50%` so the collector refreshes RAM credentials without dropping healthy gNMI streams
- **AND** credential rotation, revocation, or expiry tears down the session, zeroizes in-memory secrets, and stops new publishes

#### Scenario: Unauthorized or invalid configuration
- **WHEN** a caller lacks permission, a path is outside the profile, a sample interval is non-positive for `SAMPLE`, or a credential grant is missing or fails TLS verification
- **THEN** the change or access fails closed with a redacted failure state and sends no subscription

### Requirement: Edge NATS Leaf durability and pool enrollment
The platform SHALL support identical collector operation behind a hub NATS cluster or an edge NATS Leaf site by mirroring `KV_serviceradar-gnmi-desired` to the leaf JetStream domain and enrolling collectors via `serviceradar-cli` / `srctl` and `edge-onboarding`.

#### Scenario: Edge leaf offline desired-state continuity
- **WHEN** `NatsLeafConfigGenerator` provisions an edge site `edge_<site_id>` with a JetStream mirror of `KV_serviceradar-gnmi-desired` sourced from `$JS.hub.API` and a local `KV_gnmi_block_leases` bucket in `$JS.edge_<site_id>.API`
- **THEN** an edge collector connected to `local-leaf` continues reading desired assignments, holding local HA block leases, and buffering telemetry during a WAN disconnect from the hub
- **AND** `raw_telemetry_subjects` (`metrics.>`, `events.>`) remain denied on core-NATS leaf links

#### Scenario: Collector pool enrollment
- **WHEN** an operator enrolls a single collector or ReplicaSet/HA pair using `serviceradar-cli` / `srctl` (`nats-collector-creds`, `edge package`, `enroll`) into a `pool_id` targeting `local-leaf` or `hub`
- **THEN** Core registers the `gnmi-collector` `ManagedComponent` (with `host_agent_id`) and issues exact NATS permissions scoped to `KV_serviceradar-gnmi-desired` read/watch, `KV_gnmi_block_leases` read/write/CAS, `metrics.v1.b*.gnmi.>`, `events.ocsf.gnmi.>` / `events.v1.b*.ocsf.gnmi`, `serviceradar.control.gnmi.credentials.redeem`, and `serviceradar.control.gnmi.probe.<pool_id>`

### Requirement: NATS KV 128-block fenced leases and deterministic core ownership
Collector ReplicaSets and HA pairs SHALL coordinate target ownership exclusively through NATS KV 128-block fenced leases (`gnmi_block_leases`) paired with deterministic single-threaded per-core sans-I/O workers inside each collector process.

#### Scenario: Deterministic block hashing and CAS lease rebalance
- **WHEN** multiple collector replicas in a pool publish `pool.<pool_id>.presence.<replica_id>` (`[expiry_unix_ms: u64 BE][block_mask: u128 BE]`) and compute `block_for_key(device_uid) -> 0..127`
- **THEN** replicas deterministically balance blocks `pool.<pool_id>.block.000..127` via compare-and-set on KV revisions with strictly monotonic `fencing_token` values
- **AND** on planned handoff the departing replica stops dial-in and dial-out sessions for released blocks, flushes or cancels pending `jetstream_push` tickets, sets `handoff_requested: true` via `release_handoff`, and zeroizes in-memory credentials before the peer acquires the block

#### Scenario: Replay without a runtime and per-core isolation
- **WHEN** the sans-I/O simulator replays configuration, clock, jitter, IDs, frames, transport errors, and acknowledgement inputs on a worker thread (`current_thread` runtime + `LocalSet`)
- **THEN** it produces identical commands, deadlines, and output bytes with one owner per target and no shared mutable cross-worker sample queue or central publisher

### Requirement: Dial-in and grpctunnel dial-out streaming lifecycle
The collector SHALL support both dial-in gNMI `STREAM` subscriptions (`Capabilities` + `Subscribe`) and dial-out `gnmidialout` over OpenConfig `grpctunnel` with mTLS, enforcing `block_for_key(device_uid)` ownership and mixed `SAMPLE` / `ON_CHANGE` semantics.

#### Scenario: Sync, mixed subscriptions, and reconnect
- **WHEN** a target connects with mixed `SAMPLE` (counters/QoS/optics) and `ON_CHANGE` (link `oper-status`, hardware drop/WJH, BGP state) paths
- **THEN** initial updates process while status remains unsynchronized until a true `sync_response` arrives, quiet synchronized `ON_CHANGE` streams without heartbeat do not spuriously reconnect, and EOF or sync timeout marks a gap and resubscribes after bounded jittered backoff

#### Scenario: Compiled profile encoding negotiation
- **WHEN** the target returns its supported models and encodings
- **THEN** the collector selects the preferred advertised encoding according to the [gNMI compatibility rules](../../../../../docs/docs/gnmi.md#stage-2-active-unary-capabilities-probe)
- **AND** subscription setup fails visibly if no compatible encoding is available or a required model is missing

#### Scenario: Dial-out grpctunnel lease enforcement
- **WHEN** a switch registers a `tunnel_target_id` over mTLS to `--dialout-listen-addr`
- **THEN** the collector authenticates the client certificate, resolves `device_uid` from `serviceradar-gnmi-desired`, and verifies it holds the active `gnmi_block_leases` lease for `block_for_key(device_uid)`
- **AND** if the collector does not hold the lease, it rejects registration with `accept: false` so the switch can register with the lease owner
- **AND** if the collector loses the lease between registration and tunnel attachment, it rejects the `Tunnel` RPC with `FailedPrecondition`
- **AND** after successful tunnel attachment, the collector opens the reverse gNMI `Subscribe` RPC over the tunnel

### Requirement: Two-stage zero-touch gNMI discovery
The platform SHALL provide two-stage zero-touch discovery combining passive DPI `gnmi.candidate` detection in `rust/netprobe` with RBAC-protected targeted unary gNMI `Capabilities` probing.

#### Scenario: Stage 1 passive DPI candidate detection
- **WHEN** `rust/netprobe` observes a TCP flow on port `6030`, `9339`, `57400`, or `50051` carrying a TLS ClientHello with `EXT_ALPN` (`0x0010`) where `alpn_first_value` is `"h2"` (excluding cleartext HTTP/2)
- **THEN** `gnmi_tls_alpn_h2` emits a strictly privacy-minimal `DpiEvent` (`protocol: "gnmi.candidate"`, `confidence: 0.97 > 0.95`, no raw SNI strings)
- **AND** Core `discovery/decoders/dpi.ex` records `:enrichment_only` device metadata (`dpi.gnmi.candidate`) without modifying DIRE identity resolution and publishes an OCSF v1.7.0 Network Activity event (`category_uid: 4`, `class_uid: 4001`, `activity_id: 99`, `type_uid: 400199`)

#### Scenario: Stage 2 targeted unary Capabilities probe
- **WHEN** an operator triggers `POST /api/v1/gnmi/capabilities/probe` (or `--probe-capabilities` via `serviceradar.control.gnmi.probe.<pool_id>`)
- **THEN** the collector executes a unary gNMI `Capabilities` RPC over verified TLS, emits the single binary OCSF v1.7.0 Scan Activity event (`category_uid: 6`, `class_uid: 6007`, `activity_id: 1|2|6`), and returns `{supported, has_proto, openconfig_interfaces_supported, supported_models, gnmi_version, latency_ms, error_code, error_detail}`
- **AND** Core caches and returns valid collector replies without emitting a second scan event while retaining its transport-error reporting

### Requirement: Profile-driven OpenConfig, RoCEv2 QoS, and Optics DOM projection
The collector SHALL resolve prefix and relative paths using compiled profile `metric_mappings` (including AI Fabric / GPU Cluster presets for Spectrum-X, Cumulus, NVOS, Arista, and SONiC) into pooled `serviceradar.metric.v1.MetricBatch` buffers without per-leaf heap allocation in the warmed mapping loop.

#### Scenario: Interface, RoCEv2 QoS, and Optics DOM mapping
- **WHEN** a target reports `/interfaces/interface[name=*]/state` (`in-octets`, `out-octets`, `mtu`, `in-errors`, `out-errors`, `in-discards`, `out-discards`, `fcs-errors`), `/qos/interfaces/interface[interface-id=*]/state` (`ecn_marked`, `pfc_rx`, `pfc_tx`, `cnp_rx`, `cnp_tx`, `queue_drops`, `buffer_watermark`), or `/components/component[name=*]/transceiver/state` (`tx_power`, `rx_power`, `temperature`, `voltage`, `pre_fec_ber`, `post_fec_uncorrectable`)
- **THEN** borrowed frames project verbatim slash-containing keys (`"Ethernet1/1"`, `"port/1"`) into OTel-aligned `Sum` / `Gauge` metrics with exact `UINT64` raw metadata where applicable and UCUM units (`"By"`, `"1"`, `"dBm"`, `"Cel"`, `"V"`)

#### Scenario: Invalid input, deletes, and configurable batch ceilings
- **WHEN** a frame carries an empty or trim-changing key, out-of-range timestamp, or an invalid atomic group member, or a subtree is deleted
- **THEN** invalid inputs are rejected without trimming, truncating, or collapsing keys, deletes invalidate cached state without writing zero, and batch flushing respects configurable count/byte/age limits up to broker ceilings

### Requirement: OCSF v1.7.0 event publication and collector self-telemetry
The collector SHALL publish each OCSF v1.7.0 event as one OTLP `common.v1.KeyValueList` protobuf message to `events.ocsf.gnmi.v1` (or sharded `events.v1.bNNN.ocsf.gnmi`) alongside binary `MetricBatch` collector internal self-telemetry.

#### Scenario: Hardware drop WJH, ON_CHANGE transition, and lifecycle events
- **WHEN** a target emits an `ON_CHANGE` link `oper-status` flap, BGP state transition, or hardware drop / What Just Happened (WJH) notification, or the collector experiences a session lifecycle transition, fault, or telemetry gap
- **THEN** the collector emits a binary OCSF v1.7.0 event (`1008` Event Log Activity for lifecycle/fault/gap; `4001` Network Activity or `1008` for WJH/link/BGP transitions) with UUIDv7 `id`, `time`, `metadata.version = "1.7.0"`, `device`, and `observables` on `events.ocsf.gnmi.v1` (never on `events.ocsf.collector.v1`)

#### Scenario: Probe result has one scan event
- **WHEN** a CLI or request/reply probe completes with a positive or negative capability result
- **THEN** the collector publishes one binary scan event of class `6007` and exposes delivery failures separately from capability support
- **AND** Core caches a valid reply without publishing another scan and retains its transport-error handling

#### Scenario: Broker acceptance and refusal
- **WHEN** an event is ready to publish
- **THEN** the collector sends the event UUIDv7 as `Nats-Msg-Id`, sets `Nats-Expected-Stream`, and counts delivery only on a matching JetStream acknowledgement
- **AND** refusal, timeout or stream/domain mismatch cannot count as delivery, transient retries reuse the identical bytes and ID, and bounded outstanding work permits lease renewal and metrics progress

#### Scenario: Collector internal self-telemetry
- **WHEN** the collector runs active gNMI sessions
- **THEN** it periodically emits `gnmi.collector.active_sessions`, `gnmi.collector.publish_queue_depth`, `gnmi.collector.reconnects`, `gnmi.collector.dropped_points`, `gnmi.collector.gap_events`, and `gnmi.collector.puback_latency_ns` as binary `MetricBatch` points

### Requirement: Bounded binary JetStream delivery
The collector SHALL publish single-target binary batches on authorized `metrics.v1.bNNN.gnmi.<partition>.<collector>.<device>` subjects via `rust/jetstream-push` and count success only on a matching JetStream `PubAck`.

#### Scenario: Timeout, retry, and broker pressure
- **WHEN** a count, byte, or age limit closes a batch or a target exhausts queue or in-flight credit
- **THEN** retries within the duplicate window reuse the subject, frozen bytes, and `Nats-Msg-Id` while read admission pauses within bounds and other eligible targets continue progressing
- **AND** reaching a retry or drain deadline records unconfirmed work and emits a gap event without writing directly to any database

#### Scenario: Permission separation
- **WHEN** a collector attempts to publish outside its assigned pool/subjects or administer streams
- **THEN** the broker denies the operation

### Requirement: Portable TCP transport
The collector SHALL use portable TCP with verified TLS, negotiated HTTP/2 ALPN, and bounded flow-control windows, without Linux `io_uring` or a backend-selection surface.

#### Scenario: Verified TLS and ALPN h2
- **WHEN** the collector dials an assigned target over portable TCP
- **THEN** it verifies the server certificate against the configured server name and trust roots, requires negotiated HTTP/2 ALPN, and fails closed without connecting on verification failure

#### Scenario: Cancellation and reconnect
- **WHEN** an active subscription step is cancelled or fails before completion
- **THEN** the existing session is discarded so subsequent steps fail closed and a replacement subscription opens cleanly without leaking stale data

### Requirement: API-first three-step profile and interface graph integration
The platform SHALL expose gNMI profile, capability probe, and interface/QoS/optics query workflows through shared domain services, RBAC HTTP/JSON APIs, `NarrowScopes`, and SRQL before rendering the 3-step UI and `Device details > Interfaces` charts.

#### Scenario: Three-step profile authoring and narrow scope enforcement
- **WHEN** an operator creates a `"gnmi"` credential, authors a profile on `/settings/networks/gnmi` (backed by `/api/admin/gnmi-profiles*`, SRQL/tag selector, AI Fabric presets, metric checkboxes, connection mode, interval, and port), and inspects `Device details > Interfaces`
- **THEN** RBAC and `NarrowScopes` (`gnmi.manage`, `devices.view`/`gnmi.probe`) authorize API requests, and `Device details > Interfaces` renders `:gnmi` and `"gNMI Candidate"` badges, live charts, and one-click `Test Capabilities`

#### Scenario: Unambiguous interface source and query-time rate suppression
- **WHEN** SRQL queries `in:gnmi_metrics` or `in:timeseries_metrics metric_type:gnmi` for an interface with slash-containing name (`"Ethernet1/1"`, `"port/1"`)
- **THEN** charts preserve exact device-scoped interface names without inventing an `ifIndex` or double-counting SNMP, derive bps from exact cumulative deltas over positive elapsed device time, and return `NULL` across counter resets (`value < previous_value`), gaps, reconnects, or source switches

### Requirement: Reproducible synthetic capacity validation
The platform SHALL validate gNMI collection, JetStream delivery, writer ingestion, and query capacity with reproducible synthetic workloads before publishing sizing guidance while preserving JetStream-first ingestion and the exclusive telemetry backend.

#### Scenario: Staged synthetic sizing benchmark
- **WHEN** sizing runs exercise synthetic devices across worker, collector, JetStream file storage with replication and real `PubAck`, telemetry writer, active StarRocks warehouse or CNPG fallback, and concurrent SRQL graph queries
- **THEN** published working capacity reflects the largest repeated run with zero loss and no growing lag within the latency budget alongside headroom, limits, recovery catch-up, and storage growth without private or live data
