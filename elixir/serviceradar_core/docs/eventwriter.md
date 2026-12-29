# Core and the telemetry writer

Collectors publish to NATS JetStream. The standalone Rust telemetry writer
pulls messages, decodes telemetry, batches writes and acknowledges stored
data. Core provisions streams, reconciles durables and monitors delivery
lag. It also applies typed state changes for operations that belong in Core,
including inventory, alerts and the edge-record ledger.

## Tuning

Change ingestion batch sizes, flush intervals and concurrency in the
telemetry writer settings. Core stores these settings in CNPG and publishes
them to the writer as versioned snapshots. Restarting Core with batch or
processor settings does not configure the Rust service.

Core sets the following limits on JetStream resources.

| Setting | Effect |
| --- | --- |
| `EVENT_WRITER_MAX_ACK_PENDING` | Outstanding deliveries on each shared durable |
| `EVENT_WRITER_FLOW_MAX_ACK_PENDING` | Override for flow durables |
| `EVENT_WRITER_ACK_WAIT_SECONDS` | Acknowledgement deadline for shared durables |
| `EVENT_WRITER_CONSUMER_LAG_POLL_INTERVAL_MS` | Consumer lag sampling interval |

The in-flight budget and acknowledgement deadline in Telemetry Writer
settings govern ordered sources, including EVENTS, LOGS and METRICS.
Core samples lag on each provisioned shard and on the separate SNMP trap
durable, `serviceradar-event-writer-snmp-traps`.

Use `TELEMETRY_WRITER_ENABLED` for the Core integration. Keep
`EVENT_WRITER_CONSUMER_NAME` stable and identical on Core and the writer.
Changing it creates new shared and edge-record consumers with their own
delivery positions. Ordered shards and SNMP traps retain the
`serviceradar-event-writer` prefix.

For additional raw flow subjects, set `EVENT_WRITER_FLOW_EXTRA_SUBJECTS`
to the same comma-separated list on Core and the Rust writer. Use concrete
subjects under `flows.raw.` so the writer binds to each durable Core creates.
Compose passes the same value to both services.

## Connection checks

By default Core uses its NATS connection for provisioning. When using
`EVENT_WRITER_NATS_URL` for a separate connection, supply its own
`EVENT_WRITER_NATS_CREDS_FILE`, TLS policy and server name. Check that
Core and the writer reach the intended JetStream account and that their
separate credentials grant their respective permissions.

If messages accumulate, check the stream and durable on the broker, then
the writer's readiness, settings snapshot version and storage errors.
Core health reports provisioning status. A ready durable alone cannot
establish that the writer has stored a message.
