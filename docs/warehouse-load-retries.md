# Warehouse load retries

EventWriter's shared Stream Load client makes at most three attempts for a
transient connection failure, an unresolved load label, HTTP 408, 429, 500,
502, 503, or 504, or a load `Status` of `Fail` whose message matches the
case-insensitive transport and shutdown classifier in
[`StreamLoad`](../elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/stream_load.ex).
Examples include `Connection refused`, `No more data to read`, and
`Service is shutting down`. Backoff starts at 250 ms, doubles, and includes
up to 20% jitter. The call has a 90-second budget. A caller's shorter
`http_timeout` also bounds retries. Redirects and HTTP requests consume that
same budget.

Transport retries start at the frontend again, retaining the original label,
encoded body, and load headers. An uncertain commit is polled through
`get_load_state`; only COMMITTED or VISIBLE permits acknowledgement. The client
does not resubmit a running load. A load refused because its label is already
in use polls that label the same way. While the label is PREPARE or PREPARED,
whether under this caller's lost attempt or under another loader of the same
batch, the client waits and polls after 200 ms, doubling to at most 2 s, until
it commits, aborts, or the budget runs out. UNKNOWN or no answer is
unresolved, and the next attempt loads the batch again under the same label:
if a transaction exists under it after all, StarRocks refuses the label and
the client polls it as above, so the batch is not loaded twice. Only an aborted
label is retried under a new label within that Stream Load call. StarRocks
retains successful labels to prevent duplicate loading, as described in its
[Stream Load protocol](https://docs.starrocks.io/docs/sql-reference/sql-statements/loading_unloading/STREAM_LOAD/).

Across ordinary deliveries, changed row content gets a new default label so
updates load instead of reconciling an earlier version. Identical content keeps
the same label; the fingerprint's encode-time exclusions are defined in
[`StreamLoad.content_fingerprint/1`](../elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/stream_load.ex).
Delete-and-replace deliveries have a separate label lifetime so redelivery can
restore a previously replaced row; see the replacement contract in
[`Destination`](../elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/destination.ex).

StarRocks overload responses (tablet-version, running-transaction, memory, or
HTTP concurrency limits matched by `StreamLoad.transient?/1`) are not retried
within the Stream Load call, since retrying immediately would add load. After
an overload response or once the budget or attempt limit is reached, the error
returns to the processor. For transient warehouse failures (retryable load
errors, overload responses, and load-admission refusals), EventWriter NAKs the
affected records with backoff and never terminates them: JetStream durables
have no broker delivery limit (`max_deliver: -1`), so the records are
redelivered until stored or until the stream's own age or size limit removes
them. Look for `Batch holds records that failed transiently; redelivering
them`, rate-limited to one warning per batcher per minute.

Data and schema rejections such as `too many filtered rows` (and other
non-transient errors) remain batch errors. EventWriter counts them per node
against the stream's `max_deliver` limit and NAKs with backoff between
attempts. On the last attempt it splits the batch in halves so only the
failing records are lost, then emits dead-letter telemetry and the
`EventWriter gave up on a message it could not store` error log before TERM.

Warehouse primary keys protect replays regrouped into different batches. See
the [data pipeline](docs/data-pipeline.md) for backend routing.

Each failed attempt logs dataset, table, batch row count, label, attempt,
frontend/coordinator role, dialed host and port, underlying error, and whether
another attempt is planned. An unresolved label also logs a warning with the
table, label, what started reconciliation (the load's status or an HTTP
timeout), and the `get_load_state` answer: the state, the HTTP status and
body, a payload without `state`, or the transport error. Only the frontend's
response is logged, never the request. A failed load returns
`{:warehouse_load, dataset, reason}` with the underlying warehouse error.

`event_writer_warehouse_load_failures` is a delta counter tagged by dataset.
There is no partial-write counter: telemetry is not shadowed into CNPG, and a
batch is acknowledged only after its warehouse load succeeds. The counter
publishes on `metrics.event_writer.warehouse` and requires a JetStream PubAck,
with a bounded 500 ms wait. EventWriter persists the samples through the
normal metric pipeline. Their own load failures do not generate more failure
samples. Failed health publication is logged; local failure telemetry
and the Prometheus counter remain available while NATS is unavailable.

For recurring connection failures, inspect coordinator and frontend pod restart
reasons, memory usage against limits, compaction/load concurrency, and health
probe latency. A retry repair does not resolve memory exhaustion or overloaded
health endpoints. Investigate capacity before loosening probes or increasing
concurrent loads.
