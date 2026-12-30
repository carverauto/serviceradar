# Change: Collect OpenConfig, RoCEv2 QoS, and Optics telemetry over gNMI in Rust

## Why

[Issue #312](https://github.com/carverauto/serviceradar/issues/312) asks for
gNMI support so operators can collect streaming interface counters, lossless
AI fabric QoS telemetry, transceiver optics DOM metrics, and hardware event
notifications without Go collector allocation overhead, ZooKeeper coordination,
or direct collector-to-database dependencies. Edge collectors behind NATS Leaf
nodes need the exact same desired-state and high-availability lease behavior as
hub-connected collectors.

## What Changes

- Add an opt-in Rust `serviceradar-gnmi-collector` daemon supporting both
  dial-in gNMI `STREAM` subscriptions (verified TLS with ALPN `h2`) and
  dial-out `gnmidialout` over OpenConfig `grpctunnel` with mTLS.
- Make NATS KV the default control and coordination plane with zero ZooKeeper
  and zero direct collector-to-Core/CNPG dependency:
  - Core compiles desired target assignments (`serviceradar-gnmi-desired`,
    `pool.<pool_id>.target.<b64url(device_uid)>`,
    `serviceradar.gnmi.desired_target.v1`) carrying scoped, expiring
    `CredentialBrokerGrant` references (proactively renewed at `<= 50%` TTL
    and redeemed into collector RAM only; zero raw secrets in KV).
  - Edge NATS Leaf sites mirror `KV_serviceradar-gnmi-desired` locally over
    JetStream (`$JS.hub.API` -> `edge_<site_id>`) while maintaining
    `KV_gnmi_block_leases` in the collector's local JetStream domain.
  - Collector ReplicaSets and HA pairs coordinate exclusively via NATS KV
    128-block fenced leases (`gnmi_block_leases`, `pool.<pool_id>.block.000..127`,
    `presence.<replica>`, `block_for_key(device_uid) -> 000..127`) with CAS
    handoff, reusing the `rust/jetstream-pull` and
    `rust/telemetry-writer/src/worker/core_worker/leases/` pattern.
  - Enroll single or HA edge/hub collectors via `serviceradar-cli` / `srctl`
    and `edge-onboarding` into a `pool_id` targeting `local-leaf` or `hub`.
- Add 2-stage zero-touch discovery: passive DPI `gnmi.candidate` detection in
  `rust/netprobe` (TLS/ALPN `h2` on ports `6030`, `9339`, `57400`, `50051`,
  privacy-minimal `DpiEvent`) plus targeted unary gNMI `Capabilities` probing
  confirming a supported encoding and `openconfig-interfaces`.
- Add NVIDIA `otel-nv` and `gnmidialout` parity: AI Fabric / GPU Cluster preset
  profiles (Spectrum-X / Cumulus / NVOS / Arista / SONiC) covering interface
  counters/errors/discards/FCS + `ON_CHANGE` link `oper-status`, RoCEv2 QoS
  (`ecn_marked`, `pfc_rx`/`pfc_tx`, `cnp_rx`/`cnp_tx`, `queue_drops`,
  `buffer_watermark`), Optics DOM (`tx_power`, `rx_power`, `temperature`,
  `voltage`, `pre_fec_ber`, `post_fec_uncorrectable`), profile-driven
  `metric_mappings`, mixed `SAMPLE`/`ON_CHANGE` subscriptions, hardware drop /
  WJH reshaping to OCSF, and collector self-telemetry.
- Align telemetry and events with OTel and OCSF v1.7.0: high-frequency metrics
  flow as binary `serviceradar.metric.v1.MetricBatch` (`Sum`/`Gauge`, UCUM
  units) over `metrics.v1.bNNN.gnmi.*`, while collector lifecycle/fault/gap
  (`1008`), hardware drop / WJH and `ON_CHANGE` link/BGP transitions
  (`4001`/`1008`), and unary `Capabilities` probes (`6007` category `6`)
  publish OCSF v1.7.0 events as OTLP `KeyValueList` protobuf.
- **BREAKING** Switch the collector and Rust writer together on
  `events.ocsf.gnmi.v1` and its partitioned route, coordinated with the Core
  probe-ownership update. Reject JSON on those gNMI event routes. Require
  JetStream acknowledgement and a stable event ID for retries. Core records
  passive DPI `gnmi.candidate` (`4001` activity `99`) and probe transport
  failures, and caches valid probe replies without emitting a second scan.
  The collector owns each completed probe's scan event.
- Deliver an API-first 3-step gNMI Profile UI (Credentials -> gNMI Profile with
  SRQL/tag selector, AI Fabric presets, metric checkboxes, and interval/port ->
  Device Details > Interfaces live gNMI badge/charts and `Test Capabilities`).

## Impact

- Affected specs: new `gnmi-collector` and additive `telemetry-writer`
  requirements alongside `add-rust-telemetry-writer` and
  `add-passive-dpi-asset-classification`, without duplicating or contradicting
  `add-gnmic-feature-parity` (which covers full gNMIc CLI parity, `Set`/`Get`,
  arbitrary YANG tooling, and external non-JetStream sinks).
- Affected code: `rust/gnmi-collector`, `rust/jetstream-push`,
  `rust/telemetry-writer`, `rust/netprobe`, `rust/srql`,
  `elixir/serviceradar_core`, `elixir/web-ng`, `go/cmd/cli`, `go/pkg/cli`,
  credentials, NATS permissions/leaf provisioning, and packaging surfaces.
- No new metric table or direct collector-to-database path. Existing SNMP
  monitoring stays independent, DIRE identity resolution remains untouched, and
  disabled installations require no new credentials or collector process.
