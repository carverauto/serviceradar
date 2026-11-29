# Tasks

## 1. Baseline

- [ ] 1.1 On demo, record for cold and warm runs: traces list page 1 (rows read,
      latency, profile `IOTimeRemote`), span `MAX(timestamp)` over 1 day, span
      newest-first listing, and trace detail (summary + span lookups) latency.

## 2. Migration

- [ ] 2.1 Add the 0047 schema migrator step. Each run inspects the schema of
      `otel_traces`, `otel_trace_summaries` and their `__0047` counterparts and
      resumes from the first incomplete step: copy in-retention spans into a
      new-layout `otel_traces__0047` (`ORDER BY (timestamp, trace_id)`, bloom
      filter on `trace_id`) one hour per statement, planned from the source's saved
      per-hour counts, skipping hours already copied and verifying every
      planned hour holds at least its planned count; derive summaries into a new-layout `otel_trace_summaries__0047`
      (`day`, `PRIMARY KEY (trace_id, day)`,
      `PARTITION BY date_trunc('day', day)`, bloom filter on `trace_id`) from
      the new-layout span table only, one event-time day per statement
      ascending; drop the trace rollups and swap the spans; swap the
      summaries; for `traces_stats_5m` and `spans_red_1h`, recreate from the
      newest definition if missing or inactive, apply the shipped refresh
      ALTERs if the view's refresh settings differ, and complete its initial
      refresh synchronously one day partition per statement, oldest first; only then drop every remaining `__0047` table.
- [ ] 2.2 Make `PartitionRebuild` leave `otel_traces` and
      `otel_trace_summaries` to the 0047 step.
- [ ] 2.3 Tests, with hand-built span fixtures: the design's worked example
      (spans Monday 23:00 and Tuesday 02:00, `H` of 4 hours) migrates to one
      row keyed by Monday with `span_count` 2 and `timestamp` Tuesday 02:00; a
      run interrupted during the copy, during derivation, between the span
      and summary swaps, after a rollup CREATE but before its ALTER or
      refresh, and during cleanup each
      completes on re-run, and never derives from an empty or old-layout span
      table; a re-run after completion changes nothing; both rollups exist
      over the new `otel_traces` afterwards.

## 3. Summary builder and writer

- [ ] 3.1 Expose the candidate floor as `TraceSummaries.horizon_seconds/0`,
      documented as a code constant whose change must ship with a
      re-derivation of the summary table.
- [ ] 3.2 One summary builder for writer and migration: select, as today,
      the spans ingested in the window at or after the candidate floor;
      assign each selected span to the row, among those whose window
      `[day - H, day + 1 day + H)` contains it, with the smallest
      `(created_at, day)`; give the rest candidate rows on the date of the
      earliest of them and on the own date of each outside that window,
      inserting those that own a selected span; in one write per batch,
      rewrite only the rows that own a selected span, each from every span it
      owns. Rows only gain spans; nothing is retired.
- [ ] 3.3 The watermark advances only after every selected span has a row.
- [ ] 3.4 Remove the warehouse summary `prune` and its call in
      `RefreshTraceSummariesWorker`; keep the CNPG branch.
- [ ] 3.5 Tests: late spans within the horizon upsert in place across
      midnight and keep the first `day`; a late span stamped earlier than the
      row's first span joins the row; one refresh with unowned spans on two
      distant days creates two rows; with rows for D and D plus one, a late
      span in both windows counts in the row created first; a row created
      later on an earlier day leaves the first row's spans and the first row
      untouched; a selected span does not rewrite a row whose window cannot
      hold it; a span stamped more than a day
      plus the horizon in the future starts a row of its own day and leaves
      the ordinary span's key alone; a span ingested after the candidate
      floor passed its timestamp does not update its row; every row
      satisfies
      `day <= timestamp` and `date(timestamp - H) <= day`.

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
      the span query by the no-summary window when no summary is found. The
      span query returns the whole trace within its window, as today. On
      CNPG the page keeps today's behavior.
- [ ] 6.3 Tests: link with `day`; link with `day` where a split row of the
      same trace with a newer `timestamp` also lies in the window (the link's
      row opens, and its span list includes the other row's spans inside the
      window, under the 1,000-span cap with its truncation notice); link
      without `day`; `day` pointing at an expired summary whose later spans
      are still retained (they open through the raw-span path);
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
      `date(timestamp - H) <= day`, that every span belongs to exactly one
      row, and record how many traces have more than one row (the split
      frequency).
- [ ] 7.4 Confirm summary partitions expire with `otel_traces` and the
      warehouse audit log shows no row-level `DELETE` of any kind against
      `otel_trace_summaries`.
