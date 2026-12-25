# Fixes the writer must carry

Baseline: `staging` at `945de3da18` (2026-12-25), which includes #7812.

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
| #7825 (open) | The trace-summary refresh sorted whole span rows three times and exceeded the background query memory limit. It now assigns each span to one summary with disjoint intervals and one pass. The limit is back to 15% and 512 MiB, and the bisection workaround is gone. | D2 and D5: the refresh stays a core job with that SQL and its one-hour catch-up bound. The writer only publishes a refresh request, coalesced per interval, and never raises a query limit or splits a refresh. It runs no query in the background group. | W2: the refresh request is a state input in the oracle. Core's existing tests hold the SQL. |
| #7823 (open issue) | A transient store failure reaches the fifth delivery and is terminated with no copy kept. | D13, and task 1.1 in Elixir before the switch. | W3: an outage longer than the whole back-off list. Fails on any terminal acknowledgement. |
| #7824 (open issue) | Redaction and small loads limit log ingestion. | D10 deletes write-path redaction (task 1.4 in Elixir first); D5 coalesces; D3 removes the single batch process. | W1 log floor; W6. |

## Not carried, and why

| Source | Reason |
|---|---|
| #7811 (merged) | Raised the background query memory limit as a workaround. #7825 reverts it. |
| `EVENT_WRITER_WORKERS` and the divided load budget | The writer has no replica count (design D11). |

## In review when this was written

Not merged at the baseline. Task 9.2 adds each to the table above when it
merges, with what actually landed.

| Branch | What it changes | Expected carrier |
|---|---|---|
| `fix/7823-event-writer-transient-loss` | Durables lose their delivery limit; a store failure never ends a message; other failures are counted per message and given up after a limit. On its last attempt a failing batch is split in halves so that the failing messages are isolated. The exposure streams keep their immediate retry, because their snapshot pages wait for each other. This is task 1.1. | D13. The writer goes one step further: a message that is given up is first copied to the dead-letter stream. W3 fault cases to derive when it merges: a batch with one failing message on its last attempt, where only that message is given up; and an exposure snapshot whose pages wait for each other, retried at once and not after a back-off. |
| `perf/7824-secret-redaction-precheck` | `SecretRedaction.redact_text/1` checks for a separator and a key name before running its expressions. | Nothing in the writer, which does not redact (D10). The module stays for ServiceRadar's own logs and the web UI, which get the saving. Task 1.4 still removes the call from `Logs`. |
