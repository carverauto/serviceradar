# Tasks

## 1. Baseline

- [ ] 1.1 On demo, record for cold and warm runs: traces list page 1 (rows read,
      latency, profile `IOTimeRemote`), span `MAX(timestamp)` over 1 day, span
      newest-first listing, and trace detail (summary + span lookups) latency.

## 2. Migration

- [ ] 2.1 Add the 0047 schema migrator step: drop leftover
      `otel_traces__0047` / `otel_trace_summaries__0047`, create them with the
      new layouts (summaries: `day`, `span_from`, `span_to`,
      `PRIMARY KEY (trace_id, day)`, `PARTITION BY date_trunc('day', day)`,
      bloom filter on `trace_id`; spans: `ORDER BY (timestamp, trace_id)`,
      bloom filter on `trace_id`), copy in-retention spans one day per
      statement, re-derive summaries with the shared builder one event-time
      day per statement ascending, swap names, drop and recreate
      `traces_stats_5m` and `spans_red_1h` from the newest definitions and
      refresh ALTERs, force a refresh, drop the old tables. Skip a table that
      already has the new layout.
- [ ] 2.2 Make `PartitionRebuild` leave `otel_traces` and
      `otel_trace_summaries` to the 0047 step.
- [ ] 2.3 Tests, with hand-built span fixtures: a migration over old-layout
      tables yields the rows the live writer derives from the same spans; a
      run stopped before the swap and re-run completes; a re-run after
      completion changes nothing; both rollups exist over the new
      `otel_traces` afterwards.

## 3. Summary builder and writer

- [ ] 3.1 Expose the candidate floor as `TraceSummaries.horizon_seconds/0`,
      documented as safe to raise and unsafe to lower while rows written
      under the larger value remain, and the clock-skew allowance as
      `TraceSummaries.clock_skew_seconds/0` beside it.
- [ ] 3.2 One summary builder for writer and migration: defer spans stamped
      after `now + S`; select the writer's ingested spans plus the deferred
      spans the clock has just passed; assign each selected span to the
      existing row whose stored interval contains it; consume the rest in
      successive row windows, creating a row per window with `day` = date of
      its earliest span and an interval clipped to the gap between existing
      intervals; recompute each touched row from its own interval only; emit
      the split telemetry event.
- [ ] 3.3 `run_warehouse_upsert/2` runs the builder when spans were ingested
      in the window or deferred spans have become visible in it; the
      watermark advances only after every selected span has a row.
- [ ] 3.4 Remove the warehouse summary `prune` and its call in
      `RefreshTraceSummariesWorker`; keep the CNPG branch.
- [ ] 3.5 Tests: late spans within the horizon upsert in place across
      midnight and keep the first `day`; a late span stamped earlier than the
      row's first span joins the row; one refresh with unowned spans on two
      distant days creates two rows; a span in two rows' windows counts only
      in its interval's row; a span stamped beyond `now + S` is left out of
      the first summary and its day, then summarized by a later refresh that
      ingested nothing; every row satisfies `day <= timestamp` and
      `date(timestamp - H) <= day`.

## 4. Retention

- [ ] 4.1 Add `otel_trace_summaries` to the `traces` dataset in
      `ServiceRadar.Analytics.StarRocks.Retention`; update its moduledoc.

## 5. SRQL

- [ ] 5.1 Add `TraceSummaries.srql_options/0` carrying the horizon, and pass it
      from `SrqlRunner` and web-ng's SRQL client in StarRocks mode.
- [ ] 5.2 `summary_rows_sql` and `summary_stats_sql` add
      `day >= date_trunc('day', start - H) AND day <= end` when a time range
      is present, and reject a StarRocks summary request without the horizon.
- [ ] 5.3 Tests: for a worked example (window and horizon chosen by hand) the
      SQL carries the expected bound; a request without the horizon is
      rejected; parity fixtures, including rows whose newest span lies past
      midnight of their day, return the same rows as the CNPG builder.
- [ ] 5.4 Confirm `span_rows_sql` needs no change (prunes on `timestamp`).

## 6. Trace detail

- [ ] 6.1 The StarRocks summary row exposes `day`; the traces list link
      carries it when present. The CNPG row shape is unchanged.
- [ ] 6.2 On StarRocks, `TraceLive.Show` looks up the summary within
      `[day, day + 1 day + H]`, takes only the row whose `day` equals the
      link's, falls back to the newest row by trace id on a miss, and bounds
      the span query by the no-summary window when no summary is found. On
      CNPG the page keeps today's behavior.
- [ ] 6.3 Tests: link with `day`; link with `day` where a split row of the
      same trace with a newer `timestamp` also lies in the window (the link's
      row opens); link without `day`; `day` pointing at an expired summary;
      a StarRocks trace with spans but no summary; a CNPG trace with spans
      and no summary still opens with no time clause.

## 7. Verify

- [ ] 7.1 Upgrade demo; confirm both tables carry the new layout, no
      temporary tables remain, and both trace rollups exist, refresh on
      schedule and are fresh.
- [ ] 7.2 Repeat the 1.1 measurements cold and warm; page 1 over the 24-hour
      window must read at most the partitions from `date(start - H)` through
      `date(end)` (three dates near midnight, two otherwise).
- [ ] 7.3 Confirm every summary satisfies `day <= timestamp` and
      `date(timestamp - H) <= day`, that a trace's intervals are disjoint, and
      record how many traces have more than one row.
- [ ] 7.4 Confirm summary partitions expire with `otel_traces` and the
      warehouse audit log shows no row-level `DELETE` of any kind against
      `otel_trace_summaries`.
