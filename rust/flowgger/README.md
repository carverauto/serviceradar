# Flowgger with NATS JetStream
This is a fork of [awslabs/flowgger](https://github.com/awslabs/flowgger) with NATS JetStream support, integrated into ServiceRadar's monorepo. See our PR at [awslabs/flowgger#85](https://github.com/awslabs/flowgger/pull/85).

## Usage
Build: `cargo build --features nats-output --release`
Run: `./target/release/flowgger flowgger.toml`

### Multiple listeners

Keep the primary `[input]` and add `[[inputs]]` tables to accept additional
transports in the same pipeline:

```toml
[input]
type = "udp"
listen = "0.0.0.0:514"
format = "auto"
rfc3164_timezone = "UTC"

[[inputs]]
type = "tcp"
listen = "0.0.0.0:514"
format = "auto"
framing = "line"
```

All listeners feed the existing `[output]`; adding a listener does not create
another output or NATS worker group. Each listener has its own input settings
and codec instances. The primary `input.rfc3164_timezone` applies to every
listener, and `input.queuesize` controls their shared queue. A configuration
without `[[inputs]]` retains its single-input behavior.

Duplicate socket configurations and unknown input types fail startup. With
multiple listeners, a listener panic or exit fails the whole pipeline so an
embedding collector cannot continue reporting healthy after losing a listener.
A TCP listener logs a failed `accept` or a failed connection-handler thread
start to stderr and retries after 100 ms; it ends only when the listening socket
itself is unusable.

Configure `input.max_message_bytes` (default `262144`, or 256 KiB; must be a
positive integer) to bound the maximum ingress frame size for `tcp`, `tls`, and
`stdin` inputs. Connections sending a frame larger than this limit are logged
to stderr and closed without buffering the excess payload.

## JetStream publish window

The NATS output pipelines acknowledgments on each worker's connection. Configure
`output.nats_max_inflight` (default `32`) and
`output.nats_max_inflight_bytes` (default `8388608`, or 8 MiB) to bound pending
messages and their encoded payload bytes. Set the count to `1` for serial
publishing. Both values must be positive integers. A single record larger than
`output.nats_max_inflight_bytes` (or a malformed internal frame) is dropped
with a stderr warning, leaving any open batch intact so the collector keeps
serving healthy traffic.

These limits apply **per `nats_threads` worker**, including batches waiting for
retry. Each worker opens two NATS connections. The control connection checks
the stream and reads its duplicate window. The shared Rust `jetstream-push`
publisher sends the encoded bytes on a dedicated connection. Each connection
verifies its own broker when managed certificate policy is active.

Set `output.nats_url` to one or more comma-separated broker addresses using
`nats://` or `tls://` and a nonzero port. A trailing slash is allowed. Omit
inline credentials, non-root paths, queries and fragments.

For authentication, use `output.nats_creds_file` or supply both
`output.nats_tls_cert` and `output.nats_tls_key`. TLS requires
`output.nats_tls_ca_file`. Managed certificate policy requires all three TLS
files. If you set `output.nats_cert_policy_local_leaf_file`, also set
`output.nats_cert_policy_file` and specify exactly one broker whose host and
port match the enrolled local leaf binding.

Use absolute paths without `..` for the policy and local leaf binding.
On Unix, both must be regular files. The files and their parent directories
must be owned by root and must not allow group or other users to write.
Flowgger stops connection attempts on violations of these rules. A missing
file remains retryable under `output.nats_connect_attempts`.

Use 1 to 128 printable ASCII characters without whitespace or `.`, `*`, `>`,
`/`, and `\` for `output.nats_stream` (default `events`) and, if set,
`output.nats_domain`.
Set `output.nats_threads` to a positive worker count (default `1`).
Use nonnegative retry counts and delays. Setting `output.nats_connect_attempts`
to `0` (the default) allows unlimited retries. Set `output.nats_timeout` to a
positive number of milliseconds (default `30000`). Flowgger rejects invalid broker addresses,
binding mismatches and violations of these limits before connecting or
changing the stream, even with unlimited connection retries.

Retries retain the original message ID, payload, ruleset header (if present)
and admission slot. Each worker coordinates reconnects and drains pending
publishes when the input queue closes. Acknowledgments can arrive out of order.
After the first possible write, the worker allows up to 90 seconds for retries,
reserving a full publish timeout within the stream's duplicate window.
Failures before a possible write follow the configured connection retry policy.

A fatal output error stops the collector. The worker stops reading the input
queue and allows one `output.nats_timeout` to drain admitted batches, including
the open batch. If the deadline expires, the error reports the number of pending
and staged batches, even though the message labels them as records.

To compare windows on a workstation, run the synthetic benchmark once per
window. It needs `nats-server` on `PATH` or in `NATS_SERVER_BIN`, and reports
the time until the broker has stored every record:

```text
cargo run --release --features nats-output --example publish_window_bench -- \
    --window 1 --records 200000 --bytes 256
```

The byte limit covers encoded payloads awaiting acknowledgment. Each worker
can also hold one staged batch and an open batch. The upstream record queue,
control connection and TLS buffers have separate memory costs. Workers read
buffered records directly and poll pending publishes between reads. A dedicated
thread handles a blocking read when the queue is empty or another worker holds
it. Each worker can have only one such read outstanding.

## Normalized batches

The NATS output sends OTLP `ExportLogsServiceRequest` batches on
`logs.normalized.syslog`. This is the only accepted `output.nats_subject`. Each
message carries `Content-Type: application/x-protobuf`, `Nats-Msg-Id`,
`Nats-Expected-Stream` and `Sr-Log-Schema: otlp-normalized-v1`. The publisher
checks the stream and any configured `output.nats_domain` on acknowledgments.
While the first rule bundle loads, the built-in mapping supplies the columns
and `Sr-Ruleset-Id` is absent.
Once rules are active, their digest identifies each batch. Changing the
digest closes the current batch. `output.fields` supplies constant fields to
rules. The transport supplies `_remote_addr`.

A batch closes at `output.nats_batch_max_records` records (default
`256`), `output.nats_batch_max_bytes` bytes (default `262144`, capped at
`output.nats_max_inflight_bytes`) or `output.nats_batch_max_age_ms` after its
first record (default `100`). All three must be positive integers.

## Support
This fork is maintained for ServiceRadar. We welcome contributions aligned with this use case but cannot support other applications.
