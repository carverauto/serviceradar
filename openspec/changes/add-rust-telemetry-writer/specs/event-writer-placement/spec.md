## REMOVED Requirements

### Requirement: EventWriter workers run on every core replica
**Reason**: Core no longer runs EventWriter workers. The pipelines it described are deleted with the Elixir EventWriter.
**Migration**: Replaced by `telemetry-writer` "One writer service stores every telemetry stream" and "Writer replicas are interchangeable". Durable names, filters and cursors are kept ("The switch is one release and loses nothing").

### Requirement: Only the coordinator changes EventWriter's JetStream state
**Reason**: Sized each durable's `max_ack_pending` as a per-worker value times a replica count rendered by Helm. The writer has no configured replica count.
**Migration**: The coordinator-only reconciler stays the single owner of streams and durables under `telemetry-writer` "The writer never changes JetStream topology". The in-flight budget is a CNPG setting ("Writer settings live in CNPG").

### Requirement: Processors that need one writer stay on the coordinator
**Reason**: Kept six streams on one replica, so they did not scale and stalled while the coordinator moved.
**Migration**: Replaced by `telemetry-ingestion-capacity` "Single-writer processors scale by key partition" and `telemetry-writer` "Control-plane state is applied by core from state inputs".

### Requirement: Stream Load concurrency is a deployment-wide budget
**Reason**: Divided a fixed budget by `EVENT_WRITER_WORKERS`, which gave each replica one load at a time for all datasets together.
**Migration**: Replaced by `telemetry-writer` "Load admission follows the store". `EVENT_WRITER_WORKERS` is removed.

### Requirement: EventWriter health covers every replica
**Reason**: Described health per core replica hosting EventWriter workers.
**Migration**: Replaced by `telemetry-writer` "Writer health covers every replica".
