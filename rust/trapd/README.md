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

Keep `state_dir` writable on persistent storage. When the broker refuses a
batch, the bounded local spool retains the same bytes and message ID for
retry. Before upgrading a persistent `state_dir` from a pre-OTLP (JSON)
release, allow the spool to drain first; any incompatible legacy batches found
at startup are moved to `<state_dir>/spool/quarantine/` with a warning rather
than replayed or deleted, keeping OTLP delivery unblocked. Monitor spool usage,
refusals, malformed input, kernel drops and successful deliveries. The
collector publishes protobuf `MetricBatch` messages on `metrics.trapd.<instance>`
every 30 seconds by default.
