# Rust gNMI collector

This is the first executable slice of
[add-gnmi-collector](../../openspec/changes/add-gnmi-collector/design.md).
It runs against a synthetic OpenConfig peer and a disposable JetStream
server. There is no deployment, device credential input or database client.

The client verifies the device certificate and HTTP/2 ALPN, checks Capabilities
for PROTO and openconfig-interfaces, and opens a STREAM/SAMPLE subscription
for interface in-octets. Each sample produces a binary MetricBatch with the
exact decimal uint64 and the original observation time. A confirmed PubAck
releases read credit. On failure or cancellation discard the session.

- `projection` and `batch` are sans-I/O. They borrow a complete protobuf
  frame and encode into reserved storage. The mapping test counts Rust
  heap requests after warmup. TLS, HTTP/2 and JetStream have separate costs.
- `client` owns one stream, route and reusable output buffer. It accepts
  one update per notification and rejects multi-member groups as a whole.
  Only the in-octets path is requested. The projectors also cover out-octets
  and MTU. The shared publisher extraction, retries, production batching,
  assignment lifecycle and writer attribution checks remain open.
- `transport` uses portable TCP by default. The Linux comparison adapter
  owns one ring per current-thread worker. It stages socket data in owned
  buffers until completion and copies to and from the TLS I/O buffers.
  Longshore's UringIo drives its own completion loop. This experiment uses
  the io-uring crate so Tokio can poll the ring alongside tonic and NATS
  on the same thread. No direct file I/O or packet bypass is involved.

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

From the repository root, run the remote Bazel tests or use Cargo with
protoc and nats-server on PATH. NATS_SERVER_BIN can select a test binary.

```sh
bazel test --config=remote //rust/gnmi-collector:all --test_output=errors
cargo test --locked -p serviceradar-gnmi-collector
```

On a Linux machine that permits io_uring, explicitly include the transport
and comparison tests. A failed ring probe fails the comparison.

```sh
cargo test --release --locked -p serviceradar-gnmi-collector -- \
  --include-ignored --test-threads=1 --nocapture
```

The comparison alternates adapter order for five pairs. One peer on a
separate thread replays bursts of 20 points every 10 ms. Each run starts a
fresh broker, warms up for 500 points and measures 5,000 more. It checks
every PubAck sequence, stored count and final raw value. Reported CPU and
Rust allocations cover the collector thread, including its NATS client.
Copy bytes cover the TCP adapter only. Latency runs from receipt of a
complete gRPC message to PubAck. A run without ring activity in the timed
interval is invalid.

This single-target experiment cannot qualify a platform default. The full
workload matrix, memory, syscall, storage parity and rollout gates are in
[design section 6](../../openspec/changes/add-gnmi-collector/design.md#6-measure-linux-io_uring-in-the-first-vertical-slice).
