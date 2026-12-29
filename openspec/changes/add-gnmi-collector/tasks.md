## 1. First Rust vertical slice and transport qualification

The [collector harness](../../../rust/gnmi-collector/README.md) provides the
initial borrowed projection and batch wire crate. Remaining tasks cover the
standalone `serviceradar-gnmi-collector` daemon, `rust/jetstream-push` adoption,
and NATS KV / OCSF / dial-out extensions.

- [ ] 1.1 Pin OpenConfig `gnmi` and `grpctunnel` proto imports, generate Rust bindings, and add Cargo and Bazel targets for the sans-I/O library, `serviceradar-gnmi-collector` binary, and synthetic TLS/tunnel test peer.
- [ ] 1.2 Drive interface, RoCEv2 QoS, and transceiver DOM counters through `Capabilities`, `STREAM` `Subscribe`, borrowed decoding, pooled `MetricBatch` encoding, and `rust/jetstream-push` on a real test JetStream, verifying decoded values and counting-allocator steady-state zero-alloc constraints.
- [x] 1.3 Use portable TCP via `tonic::transport::Endpoint::connect` with verified TLS (AWS-LC), ALPN h2, bounded HTTP/2 windows, deadlines, cancellation/reconnect coverage, Hegel property tests and Criterion benchmarks for borrowed projection and encoding (revisiting Longshore HTTP/2 only if ALPN and client interfaces become available).
- [x] 1.4 Record the [ARM64 transport decision](design.md#6-portable-tcp-transport-and-io_uring-qualification-outcome) and remove the rejected prototype.

## 2. NATS KV control plane, 128-block leases, and edge leaf enrollment

- [ ] 2.1 Implement the Elixir Core domain service, Ash resources, migrations (clean `schema_baseline_freshness_test`), and RBAC HTTP/JSON API for gNMI profiles/assignments, projecting `serviceradar.gnmi.desired_target.v1` entries into `serviceradar-gnmi-desired` (`pool.<pool_id>.target.<b64url(device_uid)>`, `pool.<pool_id>.meta`) without ZooKeeper or direct collector-to-Core/CNPG dependencies.
- [ ] 2.2 Register the native `"gnmi"` credential descriptor, scoped rules, `CredentialBrokerGrant` (`consumer_kind: :gnmi`), `CredentialUsage`/`GuardCredentialDestroy` guards, NATS request-reply redemption (`serviceradar.control.gnmi.credentials.redeem`), and proactive `<= 50%` TTL grant renewal; verify zero secrets in KV payloads, rotation teardown, expiry, and log redaction.
- [ ] 2.3 Implement NATS KV 128-block fenced leases (`gnmi_block_leases`, `pool.<pool_id>.block.000..127`, `presence.<replica>`, `block_for_key(device_uid) -> 000..127`) in `rust/gnmi-collector` reusing `rust/jetstream-pull` and `rust/telemetry-writer/src/worker/core_worker/leases/` CAS handoff, deterministic single-threaded `LocalSet` per-core ownership, and bounded shutdown drain.
- [ ] 2.4 Provision `"gnmi-collector"` `ManagedComponent`, `:gnmi` `CollectorPackage`, `ManagedComponentRegistration`, exact `ManagedComponentNatsPermissions`, `NatsLeafConfigGenerator` JetStream mirror for `KV_serviceradar-gnmi-desired` on `edge_<site_id>` (with local `KV_gnmi_block_leases` and denied raw leaf forwarding), and `serviceradar-cli` / `srctl` pool enrollment (`local-leaf`, `hub`, HA pair).

## 3. Two-stage discovery, dial-out, AI Fabric parity, OCSF, and writer

- [ ] 3.1 Implement Stage 1 passive DPI `gnmi_tls_alpn_h2` in `rust/netprobe` on `{6030, 9339, 57400, 50051}` (TLS ALPN `h2`, confidence `0.97 > 0.95`, privacy-minimal `DpiEvent` `protocol: "gnmi.candidate"`), Core `discovery/decoders/dpi.ex` `:enrichment_only` metadata + OCSF `4001` (`activity_id: 99`) without modifying DIRE identity resolution, and Stage 2 unary `Capabilities` probe (`probe_capabilities`, `--probe-capabilities`, `serviceradar.control.gnmi.probe.<pool_id>`, `POST /api/v1/gnmi/capabilities/probe`, OCSF `6007` `category_uid: 6`).
- [ ] 3.2 Implement `gnmidialout` over OpenConfig `grpctunnel` with mTLS (`--dialout-listen-addr`), enforcing `block_for_key(device_uid)` lease verification in `gnmi_block_leases` and rejecting peer-owned targets cleanly.
- [ ] 3.3 Replace hardcoded 3-prefix and `MAX_BATCH_BYTES = 1024` limits in `rust/gnmi-collector` with compiled profile `metric_mappings`, mixed `SAMPLE`/`ON_CHANGE` subscriptions, AI Fabric / GPU presets (interface counters/errors/discards/FCS, RoCEv2 QoS `ecn_marked`/`pfc_rx`/`pfc_tx`/`cnp_rx`/`cnp_tx`/`queue_drops`/`buffer_watermark`, Optics DOM `tx_power`/`rx_power`/`temperature`/`voltage`/`pre_fec_ber`/`post_fec_uncorrectable`), deletes, atomic groups, and collector internal self-telemetry (`gnmi.collector.*`).
- [ ] 3.4 Publish collector lifecycle/fault/gap (`1008`) and hardware drop / WJH / `ON_CHANGE` link & BGP transitions (`4001`/`1008`) as OCSF v1.7.0 JSON events on `events.ocsf.gnmi.v1` / `events.v1.bNNN.ocsf.gnmi` (never `events.ocsf.collector.v1`).
- [ ] 3.5 Extend `rust/telemetry-writer/src/transforms/metrics/gnmi.rs` and `events/ocsf.rs` routing to validate physical routes, block attribution, all gNMI metric families, UCUM units, nonempty trim-invariant keys, OCSF v1.7.0 events, rule outputs, dead-letter delivery, and StarRocks-exclusive / CNPG-fallback isolation.

## 4. SRQL, API-first 3-step UI, and acceptance validation

- [ ] 4.1 Add `in:gnmi_metrics` (and `metric_type:gnmi`) in `rust/srql` and `ServiceRadarWebNGWeb.SRQL.Catalog`, preserving verbatim slash-containing interface names and suppressing query-time bps rates (`NULL`) when `value < previous_value` or across gaps, reconnects, and source switches.
- [ ] 4.2 Implement the API-first 3-step UI and `NarrowScopes` registrations (`gnmi.manage`, `devices.view`/`gnmi.probe`): Step 1 `"gnmi"` Credentials, Step 2 `/settings/networks/gnmi` (SRQL/tag selector, `dial_in`/`dial_out_grpctunnel`, AI Fabric presets, metric checkboxes, interval/port), and Step 3 `Device details > Interfaces` (`:gnmi` & `"gNMI Candidate"` badges, live interface/QoS/DOM charts, and one-click `Test Capabilities`).
- [ ] 4.3 Add opt-in Helm and Compose packaging, multi-architecture builds, and verify all Rust, Go, Elixir, contract, and Bazel remote tests (`--config=remote`).
- [ ] 4.4 Run isolated Containerlab interoperability (verified TLS, `Capabilities`, dial-in `STREAM` + `grpctunnel` dial-out, OCSF WJH/link transitions) and publish reproducible synthetic capacity benchmarks across worker, collector, JetStream hub/leaf mirror, `telemetry-writer`, StarRocks, CNPG fallback, and concurrent SRQL queries, clearly distinguishing short synthetic loopback results from multi-node capacity sizing.
