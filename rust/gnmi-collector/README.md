# Rust gNMI collector

The `serviceradar-gnmi-collector` daemon streams OpenConfig telemetry to
JetStream. Run the binary with `--help` for connection, TLS, worker and
batch settings. The collector has no database client.

## Run a collector pool

Provision the desired-state and lease KV buckets, the metrics stream and
the events stream, and make the credential redemption service available. Set
`NATS_URL` and the broker credentials for the collector, select the
assignment pool with `GNMI_POOL_ID` and give each replica a unique
`GNMI_REPLICA_ID` (defaults to `HOSTNAME`).

Each replica watches `serviceradar-gnmi-desired` once and routes each target
to its worker. Replicas compete for 128 fenced blocks in `gnmi_block_leases`.
For assigned devices, workers redeem scoped grants over
`serviceradar.control.gnmi.credentials.redeem`, keep device credentials in
memory and renew them before expiry.

For device-initiated connections, set `GNMI_DIALOUT_LISTEN_ADDR` and provide
the client CA, server certificate and server key through
`GNMI_DIALOUT_CA_FILE`, `GNMI_DIALOUT_CERT_FILE` and `GNMI_DIALOUT_KEY_FILE`.
The mTLS grpctunnel listener requires local ownership of the target block.

The client checks Capabilities before opening STREAM subscriptions.
[Profiles](src/config.rs) cover interface counters and MTU, AI Fabric
RoCEv2 QoS and optics DOM. ON_CHANGE mappings include BGP state and WJH
hardware drops. Each event is one OCSF v1.7.0 OTLP `KeyValueList` protobuf
on `events.ocsf.gnmi.v1`. Device metrics and
collector self-telemetry use binary MetricBatch messages. The shared
[JetStream publisher](../jetstream-push/src/lib.rs) tracks outstanding
PubAcks. The [writer](../telemetry-writer/src/transforms/metrics/gnmi.rs)
checks the gNMI route and metric profile before emitting rows.

Use the [event delivery guide](../../docs/docs/gnmi.md#confirm-event-delivery)
to configure the expected stream and domain. Before switching versions,
follow the
[upgrade and rollback procedure](../../docs/docs/gnmi.md#upgrade-or-roll-back-a-gnmi-pool).

## Probe a device

Run a unary Capabilities request without starting a subscription. The
probe still needs NATS to publish the OCSF class 6007 result.

```sh
serviceradar-gnmi-collector --probe-capabilities host01.example.com:57400 \
  --probe-ca-file device-ca.pem
```

For authenticated probes, supply `--probe-device-uid` and
`--probe-credential-grant-id`. The CLI prints a JSON report and exits
with a nonzero status if the target is unsupported or event delivery fails.
For pool requests and how to interpret the report, see the
[Capabilities probe guide](../../docs/docs/gnmi.md#stage-2-active-unary-capabilities-probe).

## Transport

- `projection` and `batch` are sans-I/O. They borrow a complete protobuf
  frame and encode into reserved storage. The mapping test counts Rust
  heap requests after warmup to enforce zero steady-state allocations.
  TLS, HTTP/2 and JetStream have separate costs.
- See the [transport decision](../../openspec/changes/add-gnmi-collector/design.md#6-portable-tcp-transport-and-io_uring-qualification-outcome)
  for the ARM64 comparison and the criteria for revisiting Longshore.

## TLS

The daemon and executable tests install the AWS-LC provider before
initializing TLS. Tonic uses rustls for the handshake and TLS records and checks
that the server negotiated h2.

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
bazel test --config=remote -c opt --nocache_test_results --test_output=all \
  //rust/gnmi-collector:ocsf_bench //rust/telemetry-writer:gnmi_transform_bench
cargo test --locked -p serviceradar-gnmi-collector
cargo bench --locked -p serviceradar-gnmi-collector
```

## Reproduce the loopback diagnostics

Run the Linux tests with the repository's pinned NATS server. Both use
temporary file stores and listen only on loopback.

```sh
bazel test --config=remote --test_output=all \
  //rust/gnmi-collector:leaf_replay_test \
  //rust/gnmi-collector:collector_comparison_test
```

The replay test connects two JetStream domains. A control message proves
the leaf link works. Raw metric subjects stay local and the hub sources the
edge stream. The test crashes the hub, confirms 50 more edge publications,
restarts the hub on the same store and verifies all 52 batches, including
the first and last live batches, by source sequence, subject and exact bytes.

The comparison test runs real TLS subscriptions against synthetic targets.
It checks snapshots, synchronization and every retained counter, including
interface, device, timestamp, order and integer precision above 2^53. By
default it exercises single-point batches, coalesced batches and multi-update
notifications on the native collector. To repeat the same input with gNMIc,
provide a trusted local executable (tested with v0.50.0) and a local
`nats-server` on PATH. Run from the repository root.

```sh
GNMIC_BIN="$(command -v gnmic)" GNMI_LOAD=32,2,48,3,1,48,5 \
  cargo test --locked -p serviceradar-gnmi-collector --test comparison -- --nocapture
```

The optional load tuple sets devices (1-512), workers (1-32, at most one per
device), ports (1-128), one-second rounds (1-30), updates per notification
(a positive divisor of ports), native points per batch (1-256) and native
flush interval in milliseconds (1-500). gNMIc pins each target to a single
JetStream output worker. Size the file descriptor limit and disk for the
chosen load.

Each run reports total points including snapshots, retained message and byte
counts, and time from each scheduled burst to its last stored point in
microseconds. Native MetricBatch and gNMIc SubscribeResponse messages have
different envelopes. The latter also store sync responses. Timings include
loopback scheduling and broker work. They do not measure warehouse ingestion,
network capacity or recommended fleet size.
