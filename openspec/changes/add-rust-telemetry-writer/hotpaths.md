# EventWriter hot-path audit

Read from `staging` at commit `a933e56168` on 2026-12-25; file and line
numbers below refer to `a933e56168` and are not re-indexed on later merges.
Findings whose behavior changed on `staging` since `a933e56168` carry a
"Changed since `a933e56168`" remark inline (K4, R3, R15). Nothing here was
load tested for this audit; the two timings quoted are from earlier work and
are named where they appear. Paths are relative to the repository root, with
these prefixes:

- `EW/` = `elixir/serviceradar_core/lib/serviceradar/event_writer/`
- `SR/` = `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/`
- `CORE/` = `elixir/serviceradar_core/lib/serviceradar/`

Each finding ends with what removes it in this change: **writer** (the Rust
service does not have the construct), **owner** (the core state owner that
replaces the processor), or **now** (fixed in Elixir before the cutover,
tasks section 1).

## 1. Structure: where the work runs

| # | Finding | Evidence | Removed by |
|---|---|---|---|
| S1 | Message handlers only route. Decode, normalization, redaction, enrichment and encoding all run in `handle_batch`. | `EW/pipeline.ex:213-229`, `EW/pipeline.ex:246-252` | writer |
| S2 | No batcher sets `concurrency`, so each dataset has one batch process per replica. Three replicas give a dataset three cores, whatever `processor_concurrency` says. | `EW/pipeline.ex:674-719`, `EW/pipeline.ex:128-131` | writer |
| S3 | One producer process and one NATS connection process per consumer group. Every message crosses both as an Erlang message. | `EW/pipeline.ex:88-92`, `EW/producer.ex:332-375` | writer |
| S4 | Per message the producer parses the ack subject, scans the stream list with a token-by-token subject match, reads the wall clock, builds two closures and emits a telemetry event. | `EW/producer.ex:390-439`, `EW/producer.ex:1316-1378` | writer |
| S5 | Pulls ask for at most 16 messages (64 for flows); a worker holds at most 256 unacknowledged messages (1,024 for flows). | `EW/config.ex:73-78`, `EW/config.ex:151` | writer |
| S6 | A warehouse batch is half of `max_ack_pending`: 128 messages (512 for flows), flushed after `maxAgeMs`. Rows per load is therefore messages times rows per message, not `maxRows`. | `EW/pipeline.ex:781-803` | writer |
| S7 | Each successful message is acknowledged with its own `Gnat.pub`, which is a synchronous call into the connection process that is also receiving. | `EW/pipeline.ex:194-198`, `EW/producer.ex:1230-1252`, `EW/producer.ex:1261-1287` | writer |
| S8 | Core pods run EventWriter beside Oban, Ash, RPC and PubSub under one CPU limit (default 4). | `helm/serviceradar/templates/core.yaml:1146-1152` | writer |

## 2. Store path

| # | Finding | Evidence | Removed by |
|---|---|---|---|
| W1 | Load admission is one process per node, shared by every dataset. With the defaults (`maxInFlight` 4, three replicas) a replica runs one load at a time for all datasets together. | `SR/load_admission.ex:120-194`, `SR/load_admission.ex:152-155` | writer |
| W2 | A caller waits up to 60 s for admission and a load may take 90 s. The sum exceeds the 120 s `ack_wait`, so a message can be redelivered while its load is still running. | `SR/load_admission.ex:23`, `SR/stream_load.ex:33-34`, `EW/config.ex:155` | writer |
| W3 | Every load opens a new connection to the FE and another to the redirect target: no pool, no keep-alive, a DNS lookup each time. | `SR/stream_load.ex:524-548`, `SR/stream_load.ex:639-737` | writer |
| W4 | The body is a JSON array built fully in memory, from a new string-keyed map per row. No compression. | `SR/rows.ex:98-107`, `SR/destination.ex:328-359`, `SR/stream_load.ex:536-543` | writer |
| W5 | The load label hashes every row (`term_to_binary` plus SHA-256) while the admission permit is held. | `SR/stream_load.ex:302-313`, `SR/stream_load.ex:584-615`, `SR/stream_load.ex:73-75`, `:91` | writer |
| W6 | Event document columns are decoded from JSON text and encoded again into the body. | `SR/rows.ex:633-675` | writer |
| W7 | OTel metrics load two tables one after the other; a log batch with promotions adds an `events` load; an events batch adds up to four Horizon tables. | `EW/processors/otel_metrics.ex:141`, `CORE/observability/log_promotion.ex:130` | writer |
| W8 | Each failed load attempt publishes a health metric and waits up to 500 ms for it, inside the permit. | `SR/stream_load.ex:152` | writer |
| W9 | The CNPG path uses `insert_all` in sequential chunks, not COPY. | `EW/bulk_insert.ex:39-58` | writer |
| W10 | The ten telemetry tables that migration 0039 alters are primary-key tables with one to four buckets per daily partition, so one day's writes land on one to four tablets. | `elixir/serviceradar_core/priv/starrocks/` migration 0039 | design D9 |

## 3. Per-row work

| # | Finding | Evidence | Removed by |
|---|---|---|---|
| R1 | Flows: one CNPG query per non-empty MAC address, up to two per row, with no cache. | `EW/flow_enrichment.ex:147-148`, `EW/flow_enrichment.ex:662-674` | now, then writer |
| R2 | Flows: each row with an AS path does its own upsert and one PubSub broadcast. Keys are minute buckets, locks are taken unsorted, and counters add, so a redelivered batch is counted twice. | `CORE/bgp/ingestor.ex:104`, `:177`, `:261` | now, then owner |
| R3 | Logs: secret redaction ran three large regular expressions on every string, folded every map key (downcase plus a regex replace) up to twice, and repeated that for resource and scope attributes shared by every record of a scope and for the `serviceradar.ingest` map the writer builds itself. An earlier measurement (taken before #7831) put a log row at about 320 us on one laptop core, over half of it redaction (#7824). Changed since `a933e56168`: #7831 added a precheck for text separators and sensitive key fragments before running the regexes and key-folding regex, reducing the redaction part; `Logs` still walks every row until task 1.4 deletes write-path redaction. | `CORE/logging/secret_redaction.ex:75`, `:159-166`, `:252-274`, `EW/processors/logs.ex:563-590` | now (deleted, D10) |
| R4 | JSON logs go through decode, encode, the Zen NIF (parse, evaluate, serialize) and decode again. The NIF call copies every rule in, hashes it and takes a global mutex. There is no short cut for an empty rule list. | `CORE/observability/zen/normalizer.ex:35-50`, `elixir/serviceradar_core/native/zen_nif/src/lib.rs` | writer |
| R5 | Flows: the protobuf becomes a string-keyed map, then a row plus a nested OCSF payload of which the store reads a handful of keys. The rest is built and dropped. | `EW/processors/flows.ex:362` | writer |
| R6 | Flows: a plain flow is first decoded as an attributed flow, fails, and is decoded again. | `EW/processors/flows.ex:277-284` | writer |
| R7 | OTLP points: attributes are walked and sorted twice per point, with UTF-8 validation and two string replaces per value, then hashed. | `EW/otlp_attributes.ex:134`, `:204` | writer |
| R8 | Metric points: the series key is trimmed, sorted, built and hashed per point, and tag and metadata maps are merged per point. | `CORE/observability/timeseries_series_key.ex:27` | writer |
| R9 | Logs: each record rebuilds the same ingest map, prunes attributes recursively, and generates a random UUID that a SHA-256 id then replaces. | `EW/processors/logs.ex:503-544`, `:598`, `:616-618`, `:774-792` | writer |
| R10 | Log promotion: rules are re-read every 5 s into `:persistent_term`, each write forcing a node-wide scan; every row is tested against every rule with all seven predicates evaluated. | `CORE/observability/log_promotion.ex:81`, `:175` | writer (rule index, D6) |
| R11 | Metrics: three uncached control-plane reads per batch, then one Ash changeset per SNMP fact. | `EW/processors/metrics.ex:158`, `:59-69` | writer and owner |
| R12 | Events: a telemetry handler is attached and detached around every batch, each a call into one node-wide process, and while attached it runs for every query on the node. | `EW/processors/events.ex:369` | writer |
| R13 | Flows: the interface cache upsert runs for every batch on every replica, on the same rows, unchunked. | `CORE/observability/netflow_interface_cache_refresh_worker.ex:237` | owner |
| R14 | Flows: the application classifier re-reads its rules per batch, scans them linearly per row and parses CIDRs each time. | `EW/flow_app_classifier.ex:91` | writer |
| R15 | Traces: one Oban unique insert per span batch. Changed since `a933e56168`: #7825 replaced the trace-summary refresh's span-level `ROW_NUMBER()` sorts with disjoint intervals and single-pass root selection, reverted the background memory limit to 15% and 512 MiB, and removed chunk bisection; the per-batch Oban unique insert itself stays until the writer publishes coalesced refresh requests. | `EW/processors/otel_traces.ex:196`, `:204-213` | owner |

## 4. Work that grows faster than the batch

| # | Finding | Evidence | Removed by |
|---|---|---|---|
| B1 | Alert admission holds a cluster-wide advisory lock for the whole batch, and appends keys with `++` per 500 records. | `EW/alert_admission_backlog.ex:126`, `CORE/observability/stateful_alert_engine/inbox.ex:62` | `scale-alert-evaluation-pipeline` |
| B2 | Event summaries for a whole batch, with full metadata, are one PubSub message to every node. | `CORE/events/pubsub.ex:56` | owner |
| B3 | The CNPG log insert makes one pass plus a de-duplication per column, comparing whole JSON strings. | `EW/processors/logs.ex:657` | writer (COPY) |
| B4 | Events are de-duplicated and sorted twice per batch. | `EW/processors/events.ex:140` | writer |

## 5. Replica set

| # | Finding | Evidence | Removed by |
|---|---|---|---|
| K1 | `EVENT_WRITER_WORKERS` is rendered from `core.replicas`. It sizes `max_ack_pending` and divides the load budget, so the real replica count (a scale-out, a pod that is down) is not what the limits follow. | `helm/serviceradar/templates/core.yaml:533-538`, `EW/config.ex:436-448` | writer |
| K2 | Nothing hands back a stopping replica's fetched messages. The producer has no drain callback and only closes its connection, so those messages wait out `ack_wait` (120 s) before another replica sees them. | `EW/producer.ex:382-384`, `EW/pipeline.ex:100-110` | writer |
| K3 | Streams whose processors need one writer are consumed by the coordinator only, so they do not scale and stall while the coordinator moves. | `EW/config.ex:146`, `:450-480` | owner (leases) |
| K4 | A failure that was not classified transient was redelivered at once, and the fifth delivery was terminated with only a log line; StarRocks overload errors and CNPG errors were not classified transient (#7823). Changed since `a933e56168`: fixed in the Elixir EventWriter by #7833 (unlimited broker `max_deliver`, transient classification for store overload and CNPG errors, last-attempt batch bisection); what remains is that a message given up after repeated failures is ended without a copy, which the writer's dead-letter stream closes. | `EW/pipeline.ex:596-614`, `SR/stream_load.ex:251-300` | fixed (#7833); dead-letter in writer |
| K5 | Rows that StarRocks filters out of a load that otherwise succeeds are logged and counted, then acknowledged. They are not stored anywhere. | `SR/destination.ex:250-252`, `:409-428` | writer (dead letter) |

## 6. Cost that moving the code does not remove

Rule evaluation. A Criterion benchmark in `consolidate-log-collectors`
(`performance.md`, 2026-11-17, shared remote executor) measured the Rust
collector's normalized encode at 7.4 us per record with no rules and 79.7 us
with the five bundled syslog rules. Rule evaluation is the same engine in the
collector, in the NIF and in the writer, so it costs the same wherever it
runs. Design D7 gives the bundled rules a compiled fast path and skips a rule
whose guard cannot match.

## 7. Looked expensive, is not

- `DeviceCorrelationCache` and `ServiceCatalogCache`: public ETS tables read
  directly, with read and write concurrency on.
- Signal counts, metric decode telemetry and the log, OTel and flow count
  broadcasts: once per batch.
- `MetricAlertAdmission`: a process-dictionary cache with a 5 s TTL.
- `TraceWriteGate`: atomics. `LogRateLimit`: used only on failures.
- Provider lookup: a trie NIF memoized per address per batch.
- `Destination` already encodes a row once and sizes loads by bytes and rows.
