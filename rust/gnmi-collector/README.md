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

Workers watch `serviceradar-gnmi-desired` and compete for 128 fenced blocks
in `gnmi_block_leases`. For assigned devices they redeem scoped grants over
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

Configure `GNMI_EVENTS_STREAM` (default `events`) and, where applicable,
`SERVICERADAR_GNMI_NATS_DOMAIN` to match the local store. JetStream
acknowledgements must match this route. Retries preserve the UUIDv7
`Nats-Msg-Id` and encoded bytes. Before switching versions, drain both
the leaves and the hub with the existing writer. Follow the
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
The pool accepts requests on `serviceradar.control.gnmi.probe.<pool_id>`.
The responder returns the capability report independently of the storage
acknowledgement. It logs scan delivery errors. Core caches a valid reply
without publishing another scan.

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
