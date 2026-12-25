# Fixes the writer must carry

Baseline: `staging` at `8382a24180` (2026-12-25), which includes #7812, and
#7825, #7831 and #7833 on `staging` (landed after this branch's base
`a933e56168`).

Two mechanisms keep a fix from being lost in the move (design D14):

- **Transform behavior** (what a record becomes) is held by the parity
  oracle. A change to an Elixir processor must update the oracle's expected
  output, and the Rust transform then fails until it follows. Such fixes need
  no entry here.
- **Runtime behavior** (pulls, retries, acknowledgement, admission, logging)
  is not visible to the oracle. Each such fix made after the baseline gets a
  row below, with the decision that carries it and a gate case that fails
  without it.

Watched paths, reconciled against commit history by task 9.2:

- `elixir/serviceradar_core/lib/serviceradar/event_writer/`
- `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/` files
  `destination.ex`, `stream_load.ex`, `load_admission.ex`, `rows.ex`,
  `workload.ex`, `trace_summaries.ex`
- `elixir/serviceradar_core/lib/serviceradar/jobs/refresh_trace_summaries_worker.ex`
- `elixir/serviceradar_core/lib/serviceradar/edge/projectors/`

## Carried

| Source | What it fixed | Carried by | Gate case |
|---|---|---|---|
| #7812 (merged 2026-12-25) | A `no_wait` pull that returned some but not all of its batch got no closing status, so its remaining budget stayed reserved for 5 s and the consumer stalled. | D4: long-poll pulls with an expiry and heartbeats; every pull is settled on status, completion or expiry, and no pull capacity is tracked for a pull that has ended. | W3: 3 messages available to a pull of 64, then more arrive. Fails if the next messages wait for a stale-pull timeout. |
| #7812 | One busy exposure bucket out of 16 failed the whole batch, so the 15 that had loaded were redelivered and loaded again. | D13: units that commit independently are acknowledged independently; only the failed unit is retried. | W3: 16 buckets, one held by another replica. Fails if a committed bucket is loaded twice. |
| #7812 | Expected contention between replicas was logged as a warning on every collision. | D13: contention between replicas is counted and logged at debug; lost ownership and an unavailable session stay rate-limited warnings. | W3: asserts on the log level of each of the three reasons. |
| #7825 (merged on `staging` 2026-12-25) | The trace-summary refresh sorted whole span rows with `ROW_NUMBER()` and exceeded the background query memory limit. `StarRocks.TraceSummaries` now computes pairwise-disjoint ownership intervals with `LAG`/`LEAD` and picks roots in one pass with `min_by(named_struct(...), key)`. `Workload` reverted the background group to 15% and 512 MiB, and `RefreshTraceSummariesWorker` removed chunk bisection. | D2 and D5: the refresh stays a core job with that SQL and its one-hour catch-up bound. The writer only publishes a refresh request, coalesced per interval, and never raises a query limit or splits a refresh. It runs no query in the background group. | W2: the refresh request is a state input in the oracle. Core's existing tests hold the SQL. |
| #7833 (merged on `staging` 2026-12-25, #7823) | `ConsumerReconciler` sets broker `max_deliver: -1` (unlimited) on every EventWriter durable; `TransientFailure` classifies StarRocks transport/overload errors (`StreamLoad.transient?/1`: `too many versions`, running txn limits, memory limits, `exceed http cuncurrent limit`, admission refusals), CNPG/Postgrex outage/rollback SQLSTATE classes (`08`, `40`, `53`, `57`, `58`) and `55P03`/`25006` (including Ash `UnknownError` wrappers), `DBConnection.ConnectionError`, `:trace_migration_paused` and exposure contention/session errors as transient so they always `{:nack, backoff}` and never end a delivery. Non-transient failures are counted per `{stream, stream_sequence}` in `FailureLog`/`RetryLimit` against the stream's limit; `BatchRun` recursively splits a non-transient failing batch in halves on a message's last attempt so failing messages are isolated while healthy ones store; unlimited streams (exposure) keep immediate `:nack` without backoff because snapshot pages wait for each other. This delivered task 1.1. | D13. The writer carries all of this and adds task 4.4: a message that is given up is copied to the dead-letter stream before `+TERM`, rather than ended with only a log line. | W3: (1) a store outage longer than the whole back-off list (fails on any terminal acknowledgement); (2) a batch with one failing message on its last attempt, where only that message is isolated and dead-lettered while the rest store; (3) an exposure snapshot whose pages wait for each other, retried immediately without back-off. |
| #7831 (merged on `staging` 2026-12-25, #7824) | `SecretRedaction` precompiles `:binary.compile_pattern/1` matchers for text separators (`=`, `:`, `{`) and shortest sensitive key fragments. `redact_text/1` skips its three regexes unless the text contains a separator and (after ASCII downcasing) a key fragment; `fold_key/1` skips its regex replace unless the downcased key contains a key fragment. | Nothing in the writer, which does not redact (D10). `SecretRedaction` stays for ServiceRadar's own logs and the web UI, which keep the saving. Task 1.4 still removes the `redact_log_row` call from `Logs`. | None in the writer (D10); W1 log floor and W6 cover log throughput. |
| #7824 (open issue) | Write-path redaction (still called per row in `Logs`, though reduced by #7831) and small loads limit log ingestion. | D10 deletes write-path redaction (task 1.4 in Elixir first); D5 coalesces; D3 removes the single batch process. | W1 log floor; W6. |

## Not carried, and why

| Source | Reason |
|---|---|
| #7811 (merged) | Raised the background query memory limit as a workaround. #7825 (merged) reverted it. |
| `EVENT_WRITER_WORKERS` and the divided load budget | The writer has no replica count (design D11). |
