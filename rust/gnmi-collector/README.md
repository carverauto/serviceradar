# Rust gNMI collector

This is the first executable slice of
[add-gnmi-collector](../../openspec/changes/add-gnmi-collector/design.md).
It runs against a synthetic OpenConfig peer and a disposable JetStream
server over portable TCP. There is no deployment, device credential input
or database client.

The client dials the target with `tonic::transport::Endpoint::connect`,
verifies the device certificate and HTTP/2 ALPN, checks Capabilities for
PROTO and openconfig-interfaces, and opens a STREAM/SAMPLE subscription
for interface in-octets. Each sample produces a binary MetricBatch with the
exact decimal uint64 and the original observation time. A confirmed PubAck
releases read credit. On failure or cancellation the session is discarded.

- `projection` and `batch` are sans-I/O. They borrow a complete protobuf
  frame and encode into reserved storage. The mapping test counts Rust
  heap requests after warmup to enforce zero steady-state allocations.
  TLS, HTTP/2 and JetStream have separate costs.
- `client` owns one stream, route and reusable output buffer on a single
  current-thread Tokio worker. It accepts one update per notification and
  rejects multi-member groups and delete notifications (including mixed
  update/delete notifications) as a whole until stateful delete tracking is
  implemented. Only the in-octets path is requested and published by the
  active subscription; the projectors also cover out-octets and MTU. The
  shared publisher extraction, retries, production batching, assignment
  lifecycle and writer attribution checks remain open.
- Transport is portable TCP only. A paired Linux ARM64 prototype comparing
  a worker-owned `io_uring` adapter against portable TCP failed the CPU
  and tail-latency qualification gates in
  [design section 6](../../openspec/changes/add-gnmi-collector/design.md#6-portable-tcp-transport-and-io_uring-qualification-outcome),
  so `io_uring` and multi-backend transport selection were removed.

## TLS

The executable tests install the AWS-LC provider before starting either
endpoint. Tonic uses rustls for the handshake and TLS records and checks
that the server negotiated h2. A future collector binary must install the
same provider before initializing any TLS clients.

[Longshore M29](https://github.com/carverauto/longshore/blob/main/bench/results/m29-tls-providers.md)
measured AWS-LC with caller-owned record buffers. Those numbers do not
measure this gRPC stack. Longshore 0.4.0 does not expose negotiated ALPN
through its handshake API, and its HTTP/2 proposal alone cannot supply the
gRPC client. Revisit the record adapter when those interfaces are available.

## Verification

From the repository root, run the remote Bazel tests (covering unit tests,
Hegel property tests, real JetStream integration with cancellation and
reconnect checks, zero-allocation mapping verification and the Criterion
benchmark smoke target) or use Cargo with protoc and nats-server on PATH.
`NATS_SERVER_BIN` can select a test binary.

```sh
bazel test --config=remote //rust/gnmi-collector:all --test_output=errors
cargo test --locked -p serviceradar-gnmi-collector
cargo bench --locked -p serviceradar-gnmi-collector
```

Loom applies when there is production shared synchronization to model; the
portable single-worker path has no custom concurrency or shared mutable
synchronization, so no vacuous Loom model is included. TLA+ applies at the
later cross-worker assignment handoff if warranted.
