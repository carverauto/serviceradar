# serviceradar-trapd

Trapd receives SNMPv1 traps, SNMPv2c traps and SNMPv2c informs over UDP.
It translates varbinds using the local MIB catalog, groups records by source
block and publishes zstd-compressed OTLP protobuf batches to JetStream.

## Configuration

For a local broker and an unprivileged UDP port, use this configuration file.

```json
{
  "listen_addr": "127.0.0.1:1162",
  "nats_url": "nats://127.0.0.1:4222",
  "partition": "default",
  "state_dir": "./trapd-state"
}
```

Start the receiver with `serviceradar-trapd --config trapd.json`.
For deployment, use the chart or the generated collector bundle. They
configure NATS authentication and the correct JetStream domain. Restrict
UDP ingress to monitored devices. The optional gRPC listener requires mTLS.

## Published message

Core provisions the `SNMP_TRAPS` work queue with file storage, a finite byte
limit, no age limit and discard-new behavior. The collector needs publish
permission on its partition and subscribe permission on its acknowledgement
inbox. It never creates or resizes the `events` stream.

Trapd sets `Nats-Expected-Stream` from `nats_stream`, which defaults to
`SNMP_TRAPS`. If you use a different queue, set this to the stream that owns
the trap subjects. JetStream rejects a mismatched stream name.

Each message has an OTLP `ExportLogsServiceRequest` body compressed with zstd,
the header `Sr-Log-Schema` set to `otlp-normalized-v1` and a stable `Nats-Msg-Id`.
Subjects follow `traps.snmp.v1.<partition>.b<block>`, with blocks 000 through
127. Each byte outside ASCII letters, digits and hyphens becomes an underscore
and two lowercase hex digits. For example, `site.east` becomes `site_2eeast`.
The Rust telemetry writer decodes the partition from the subject, checks the
schema and attributes confirmed source addresses within that partition.

The header community and forwarded `snmpTrapCommunity` varbind are withheld.
Records include the trap OID, source address, available MIB names, severity
and varbinds under `attributes.snmp`. A partial decode includes the number of
undecoded bytes without the original packet.

## Delivery and counters

Keep `state_dir` writable on persistent storage. The per-attempt timeout
(`publish_timeout_ms`) defaults to 5000 ms with a minimum of 100 ms. If
delivery still fails after retries or the inform deadline expires, trapd
queues the same bytes and message ID for replay in the bounded local spool.

Before upgrading a persistent `state_dir` from a pre-OTLP (JSON)
release, allow the spool to drain first. During startup and replay, trapd moves
corrupt or incompatible legacy batches to `<state_dir>/spool/quarantine/` and
logs a warning rather than replaying or deleting them. Inspect quarantined
files separately. Valid batches continue to drain.

Monitor spool usage, refusals, malformed input, kernel drops and successful
deliveries. The collector publishes protobuf `MetricBatch` messages on
`metrics.trapd.<instance>` every 30 seconds by default.
