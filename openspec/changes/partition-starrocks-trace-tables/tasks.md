# Tasks

## 1. Baseline

- [ ] 1.1 On demo, record for cold and warm runs: traces list page 1 (rows read,
      latency, profile `IOTimeRemote`), span `MAX(timestamp)` over 1 day, span
      newest-first listing, and trace detail (summary + span lookups) latency.

## 2. Layout and 0047

- [ ] 2.1 Add `TraceLayout`: `legacy` or `partitioned` from both trace
      tables' keys in `information_schema.tables_config`, cached per
      node for one minute (`current/0`, `forget/0`), read uncached through an
      injected connection for the schema migrator and the retention applier.
- [ ] 2.2 Add the 0047 code step: a warehouse with a row in `otel_traces` or
      `otel_trace_summaries` gets no DDL and is recorded at once; empty
      tables get partitioned `__0047` tables, the summary swap, the span swap
      (which completes the layout flip), a carry of any rows the old span table holds
      with `created_at` set to now, the rollups dropped and recreated on
      their shipped schedule without reading their status (a 3.5 Frontend in
      its first minute lists none), a second carry after a pause, and the temporary tables
      dropped. A run after the summary swap finishes the rest; a run before
      it drops its unswapped temporary tables and decides again.
- [ ] 2.3 `PartitionRebuild` treats an `otel_traces` sorted
      `(timestamp, trace_id)` as current; legacy tables are handled as before.
- [ ] 2.4 Tests: a warehouse with rows gets no write and stays legacy; empty
      tables become partitioned with active scheduled rollups and no copy or
      refresh; a span written between the check and the swap is kept and
      summarized; a run interrupted after the summary swap completes, one
      interrupted before it stays legacy when rows arrived; live StarRocks
      coverage of both paths and of the migrator end to end.

## 3. Summary builder and writer

- [ ] 3.1 Expose the candidate floor as `TraceSummaries.horizon_seconds/0`,
      documented as a code constant whose change must ship with a
      re-derivation of the summary table.
- [ ] 3.2 One summary builder for the partitioned layout: select, as today,
      the spans ingested in the window at or after the candidate floor;
      assign each selected span to the row, among those whose window
      `[day - H, day + 1 day + H)` contains it, with the smallest
      `(created_at, day)`; give the rest candidate rows on the date of the
      earliest of them and on the own date of each outside that window,
      inserting those that own a selected span; in one write per batch,
      rewrite only the rows that own a selected span, each from every span it
      owns. Rows only gain spans; nothing is retired.
- [ ] 3.3 The watermark advances only after every selected span has a row.
- [ ] 3.4 `TraceSummaries.upsert/4` and `expire/2` branch on `TraceLayout`:
      legacy keeps `upsert_sql/4` and the hourly `prune/2`, partitioned runs
      the 3.2 builder and deletes nothing. The worker calls `expire/2` where
      it called `prune/2`; keep the CNPG branch.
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

- [ ] 4.1 On the partitioned layout the applier also sets
      `partition_live_number` on `otel_trace_summaries` for dataset `traces`;
      on the legacy layout it does not. Update the `Retention` moduledoc.

## 5. SRQL

- [ ] 5.1 Add `TraceSummaries.srql_options/0` carrying the horizon and
      `trace_layout` (`legacy` when the layout cannot be read), and pass it
      from `SrqlRunner` and web-ng's SRQL client in StarRocks mode.
- [ ] 5.2 On `trace_layout` = `partitioned`, `summary_rows_sql` and
      `summary_stats_sql` add
      `day >= date_trunc('day', start - H) AND day <= end` when a time range
      is present, and reject a StarRocks summary request without the horizon.
- [ ] 5.3 Tests: for a worked example (window and horizon chosen by hand) the
      SQL carries the expected bound; a request without the horizon is
      rejected; parity fixtures, including rows whose newest span lies past
      midnight of their day, return the same rows as the CNPG builder.
- [ ] 5.4 Confirm `span_rows_sql` needs no change (prunes on `timestamp`).

## 6. Trace detail

- [ ] 6.0 JSON:API summaries index: on the partitioned layout serve each
      trace's newest matching row with its `day`; on the legacy layout read
      the table as before with `day` null; `day` is neither filterable nor
      sortable on any backend.
- [ ] 6.1 The partitioned StarRocks summary row exposes `day`; the traces list link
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

- [ ] 7.1 Install fresh on StarRocks 3.5 (Compose) and on the shipped Helm
      StarRocks; confirm both tables carry the partitioned layout, no
      temporary tables remain, both trace rollups are active on schedule, and
      the summary worker writes rows.
- [ ] 7.2 Upgrade a warehouse with trace data; confirm 0047 issues no DDL,
      the tables are unchanged, and summaries, retention, the JSON:API index
      and SRQL behave as before.
- [ ] 7.3 On a partitioned warehouse, measure traces list page 1 cold and
      warm; it must read at most the partitions from `date(start - H)`
      through `date(end)` (three dates near midnight, two otherwise).
- [ ] 7.4 Confirm every partitioned summary satisfies `day <= timestamp` and
      `date(timestamp - H) <= day`, and that summary partitions expire with
      `otel_traces` with no row-level `DELETE` against
      `otel_trace_summaries`.

## 8. Future: online migration of warehouses with trace data (design Decision 8)

- [ ] 8.1 Separate change: background, throttled backfill and derivation;
      catch-up passes; a seconds-long writer pause with JetStream retaining
      spans; atomic swap that flips `TraceLayout`; rollup rebuild; abort and
      retry when the pause bound is exceeded.
