# Change: Collect OpenConfig interface metrics over gNMI in Rust

## Why

[Issue #312](https://github.com/carverauto/serviceradar/issues/312) asks for
gNMI support. Operators should be able to subscribe to device counters and
gauges and query them alongside existing metrics. A switch can send many
keyed leaves per notification. Allocating a path tree and converting each
value through JSON would waste CPU and memory before reaching JetStream.

## What Changes

- Add an opt-in Rust collector that dials inventory devices over verified
  TLS, discovers capabilities and requests read-only gNMI STREAM
  subscriptions. Start with OpenConfig interface counters and gauges.
- Run one independent worker per assigned core. Separate a deterministic
  sans-I/O library and borrowed protobuf views from gRPC and NATS I/O.
- Publish existing binary `serviceradar.metric.v1.MetricBatch` messages to
  sharded JetStream metrics subjects. Extend the Rust telemetry writer to
  validate attribution and reuse its metrics transform and storage path.
- Use platform assignment and credential services. Verify interoperability
  with Arista cEOS in Containerlab and measure sustained delivery with
  synthetic devices over portable TCP sockets (a Linux io_uring prototype
  failed the CPU and tail-latency qualification gates and was removed).

## Impact

- Affected specs: new `gnmi-collector` and additive `telemetry-writer`
  requirements alongside `add-rust-telemetry-writer`.
- Affected code: new Rust collector and library, pinned OpenConfig protobuf
  inputs, `rust/telemetry-proto`, `rust/telemetry-writer`, existing API,
  credentials, NATS permissions, build and packaging surfaces.
- No new metric schema, table, consumer family or direct database path.
  Existing SNMP monitoring stays independent. Disabled installations need
  no new device credentials or collector process.
- This proposal covers the monitoring slice of #312. Implementation and
  lab deployment follow approval.
