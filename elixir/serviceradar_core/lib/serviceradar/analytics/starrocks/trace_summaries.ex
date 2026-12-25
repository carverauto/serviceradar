defmodule ServiceRadar.Analytics.StarRocks.TraceSummaries do
  @moduledoc """
  The warehouse half of `ServiceRadar.Jobs.RefreshTraceSummariesWorker`.

  With StarRocks enabled, EventWriter writes spans to `otel_traces` in the
  warehouse only (`priv/starrocks/0022`), so trace summaries are derived there
  too, into the warehouse `otel_trace_summaries`. The worker keeps its
  ingest-time watermark and its advisory lock in CNPG, which is control-plane
  state, and calls this module for every statement that reads spans or writes
  summaries.

  The summary table has one of two layouts, which
  `ServiceRadar.Analytics.StarRocks.TraceLayout` reads from the warehouse;
  `upsert/4` and `expire/2` follow it. The span probes are the same on both.

  ## Legacy layout

  `otel_trace_summaries` is keyed by `trace_id` alone and not partitioned.
  Every warehouse that applied `priv/starrocks/0022` before it shipped the
  partitioned layout stays on it until migrated with
  `ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration`.

  `upsert_sql/4` is the CNPG worker's `upsert_sql` in StarRocks SQL, with the same
  meaning: the traces with a span ingested in the window, each summarized over
  all of its spans from the last four hours and inside retention; the root is
  the true root span (NULL parent) when there is one, otherwise the earliest
  span; `timestamp` is the newest span's; `service_set` is the sorted distinct
  service names, leaving out one wider than its 1024-byte element
  rather than cutting it; `error_count` counts `status_code = 2`. The table's primary
  key is `trace_id`, so a re-run upserts. Unlike CNPG it rewrites every
  summary it computes, not only the changed ones, so its count is the rows
  written. `prune/2` deletes the summaries older than the retention.

  ## Partitioned layout

  `priv/starrocks/0022` creates it on a new warehouse (OpenSpec
  `partition-starrocks-trace-tables`). The summary table is partitioned by a
  stored `day` and keyed `(trace_id, day)`. `day` is a UTC midnight fixed when
  the row is created and never changed afterwards, so a row never moves
  partition. `created_at` is the instant the row was first written and never
  changes either. A row with day `D` has the window
  `W(D) = [D - H, D + 1 day + H)`, `H` being `horizon_seconds/0`. Rows expire
  by partition under the `traces` retention, so nothing deletes them.

  A span belongs to the row of its trace, among those whose window contains
  it, with the smallest `(created_at, day)`: the first-created row wins. A
  row created later never takes a span an existing row owns, so rows only
  gain spans, and a row's aggregates are computed from its own spans only.
  The row-key invariant is that every span a row owns lies in `W(day)`, and
  that the row owns a span at or after `day`, so `day <= timestamp` and
  `date(timestamp - H) <= day`; SRQL's `day` partition bound relies on
  these. A row's `day` need not be the date of its earliest span: a
  candidate row can keep only spans near the end of its window.

  The builder's input is the spans ingested in the run's window that arrived
  no more than `H` after their event time, `timestamp >= created_at - H`
  (the legacy layout's floor is `H` before the window's end). Whether a span
  is a candidate depends on the span alone, so a window, the worker's replay
  of it, and a retry all give the same answer for the same ingest time. The
  statements also carry the bound it implies, `timestamp >= from - H`, so
  that StarRocks prunes partitions. A run reads the dates of the selected
  spans, so the write reads only the partitions those dates need (a span far
  from the others does not widen it to the days between); that read and the
  check after the write have no upper bound, so they find a future-stamped
  span. It then writes once, in one `INSERT` that:

    1. finds each selected span's owner among the existing rows of its trace;
    2. for a trace with selected spans no existing row owns, makes a
       candidate row on the date of the earliest of them, `D0`, and one on
       the own date of each of them outside `W(D0)`; candidates share the
       run's `created_at`, so among them the earlier day wins, while a row
       of any earlier run, stamped earlier to the microsecond, wins over
       them;
    3. applies the same ownership rule over existing and candidate rows,
       keeps the candidates that own a selected span, and rewrites only the
       rows that own a selected span, each from every span it owns.

  A row that owns no selected span is not written. A re-run writes the same
  rows with the same values. The write takes the selected spans on the
  dates read first; after it the run re-reads the selected spans and fails
  if one lies outside those dates or the exact time range read (a span that
  arrived in between), so the worker's watermark holds and the next run
  covers it.

  ## Both layouts

  Every span read carries the 4-hour `timestamp` floor, which lets StarRocks
  prune old day partitions while remaining comfortably above the measured
  ~2h30m max ingest lag. A span ingested after the candidate floor has
  passed its timestamp is not selected and does not update its summary by
  itself; spans older than the warehouse traces retention never enter a
  summary.

  StarRocks evaluates `NOW()` in the Frontend's time zone while the tables hold
  UTC, so every instant is passed in as a UTC literal.

  Callers may inject the transport with `:query`, the arity-1 seam the other
  warehouse readers use, and bound a statement with `:timeout` (ms). With
  `:query` the layout is read through it too.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Query
  alias ServiceRadar.Analytics.StarRocks.TraceLayout

  @horizon_seconds 14_400
  @day_seconds 86_400
  @max_service_set_name_bytes 1024
  @srql_horizon_option "trace_summary_horizon_seconds"
  @srql_layout_option "trace_layout"

  @summary_columns ~w(trace_id day timestamp root_span_id root_span_name root_service_name
                      root_service_namespace deployment_environment root_span_kind
                      start_time_unix_nano end_time_unix_nano duration_ms status_code
                      status_message service_set span_count error_count refreshed_at
                      created_at)

  @doc """
  The late-span horizon `H`, in seconds: the writer's candidate floor, and
  the slack of every summary row's window `[day - H, day + 1 day + H)`.

  This is the single definition. SRQL bounds the summary `day` partition with
  it (see `srql_options/0`), so neither SRQL nor web-ng holds a copy.

  It is a code constant, not a setting, and is neither safe to raise nor to
  lower on its own: the stored partitioned rows' ownership and windows were
  computed with it. A change must ship with a re-derivation of the
  partitioned summary table.
  """
  @spec horizon_seconds() :: pos_integer()
  def horizon_seconds, do: @horizon_seconds

  @doc """
  The translate options for SRQL's StarRocks trace summary queries: the
  horizon (`horizon_seconds/0`) and the warehouse's trace layout, `"legacy"`
  or `"partitioned"`, which selects the SQL that reads it.

  When the layout cannot be read it is given as `"legacy"`: that SQL reads
  only columns both layouts have, while the partitioned SQL's `day` bound
  fails on a legacy table. The query itself then meets the same warehouse
  that could not answer.
  """
  @spec srql_options() :: %{String.t() => pos_integer() | String.t()}
  def srql_options do
    layout =
      case TraceLayout.current() do
        {:ok, layout} -> layout
        {:error, _reason} -> :legacy
      end

    %{@srql_horizon_option => horizon_seconds(), @srql_layout_option => Atom.to_string(layout)}
  end

  @doc """
  Whether any span with a trace id was ingested in `(from, to]`.

  It selects by the `:layout` given (default `:legacy`) as `upsert/4` does
  on it: a `timestamp` at most `H` before `to` on the legacy layout, at most
  `H` before the span's own `created_at` on the partitioned one.
  """
  @spec any_ingested?(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def any_ingested?(from, to, opts \\ []) do
    sql = """
    SELECT 1 FROM #{spans(opts)}
    WHERE #{ingested_in(from, to, opts)}
    LIMIT 1
    """

    with {:ok, %{rows: rows}} <- run(sql, opts), do: {:ok, rows != []}
  end

  @doc """
  Whether any span was ingested after `watermark` (the trailing-refresh probe).

  The floor is `H` before `to`. The legacy worker passes the run's window
  end, the same anchor `any_ingested?/3` and `max_ingested_at/3` use there to
  decide whether the watermark can advance, so this probe cannot disagree
  with them about a span that sits right at the candidate floor. With
  `layout: :partitioned` it counts only a span that arrived at most `H`
  after its `timestamp`, the partitioned candidate rule; the partitioned
  worker passes the run's end, the watermark it commits, a bound that rule
  implies.
  """
  @spec ingested_after?(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def ingested_after?(watermark, to, opts \\ []) do
    sql = """
    SELECT 1 FROM #{spans(opts)}
    WHERE created_at > #{literal(watermark)} AND `timestamp` >= #{literal(candidate_floor(to))}#{arrival_bound(opts)}
    LIMIT 1
    """

    with {:ok, %{rows: rows}} <- run(sql, opts), do: {:ok, rows != []}
  end

  @doc "The newest ingest time in `(from, to]`, or nil when the window holds no spans."
  @spec max_ingested_at(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, DateTime.t() | nil} | {:error, term()}
  def max_ingested_at(from, to, opts \\ []) do
    sql = """
    SELECT MAX(created_at) FROM #{spans(opts)}
    WHERE created_at > #{literal(from)} AND created_at <= #{literal(to)}
      AND `timestamp` >= #{literal(candidate_floor(to))}
    """

    with {:ok, %{rows: rows}} <- run(sql, opts), do: {:ok, rows |> single() |> to_datetime()}
  end

  @doc """
  Summarizes the traces with a span ingested in `(from, to]`, on the
  warehouse's layout. `now` stamps `refreshed_at` and anchors the retention
  floor. Returns the rows written.

  On the legacy layout this is `upsert_sql/4`. On the partitioned layout
  every selected span has a row once it returns `{:ok, _}`, and a row this
  run creates gets `:created_at`, by default an instant later, to the
  microsecond, than any earlier run's in this process.
  """
  @spec upsert(DateTime.t(), DateTime.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def upsert(from, to, retention_days, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    case layout(opts) do
      {:ok, :legacy} ->
        with {:ok, result} <- run(upsert_sql(from, to, retention_days, now, opts), opts) do
          {:ok, result.num_rows || 0}
        end

      {:ok, :partitioned} ->
        selector = ingested_in(from, to, layout: :partitioned)
        build(selector, DateTime.to_date(candidate_floor(from)), retention_days, now, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Derives partitioned summary rows for every in-retention span whose event-time
  `timestamp` lies on UTC `date` (`[date 00:00:00, date + 1 day 00:00:00)`).

  Used by `ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration` to
  populate staging summaries ascending by event-time day and to re-derive
  days touched by catch-up spans, reusing the exact ownership and aggregation
  SQL of `upsert/4`.

  Options: `:spans_table`, `:summaries_table`, `:query`, `:timeout`, `:now`,
  `:created_at`.
  """
  @spec derive_day(Date.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def derive_day(%Date{} = date, retention_days, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    day_start = midnight(date)
    day_end = midnight(Date.add(date, 1))
    selector = "`timestamp` >= #{literal(day_start)} AND `timestamp` < #{literal(day_end)}"

    build(selector, date, retention_days, now, Keyword.put_new(opts, :check_bounds, false))
  end

  @doc """
  Removes expired summaries on the warehouse's layout: `prune/2` on the
  legacy layout; nothing on the partitioned one, whose rows expire by
  partition. The layout is read now, not from the node's cache, so the
  `DELETE` never reaches a partitioned table.
  """
  @spec expire(pos_integer(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def expire(retention_days, opts \\ []) do
    case TraceLayout.current(query: &run(&1, opts)) do
      {:ok, :legacy} -> prune(retention_days, opts)
      {:ok, :partitioned} -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Deletes summaries older than `retention_days` before `now`."
  @spec prune(pos_integer(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def prune(retention_days, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    cutoff = DateTime.shift(now, day: -retention_days)
    sql = "DELETE FROM #{summaries(opts)} WHERE `timestamp` < #{literal(cutoff)}"

    with {:ok, result} <- run(sql, opts), do: {:ok, result.num_rows || 0}
  end

  @doc false
  @spec upsert_sql(DateTime.t(), DateTime.t(), pos_integer(), DateTime.t(), keyword()) ::
          String.t()
  def upsert_sql(from, to, retention_days, now, opts \\ []) do
    candidate_floor = candidate_floor(to)
    retention_floor = DateTime.shift(now, day: -retention_days)
    spans_table = spans(opts)

    """
    INSERT INTO #{summaries(opts)} (
      trace_id, `timestamp`, root_span_id, root_span_name, root_service_name,
      root_service_namespace, deployment_environment, root_span_kind,
      start_time_unix_nano, end_time_unix_nano, duration_ms, status_code,
      status_message, service_set, span_count, error_count, refreshed_at
    )
    WITH candidates AS (
      SELECT t.trace_id, t.span_id, t.parent_span_id, t.name, t.service_name,
             t.service_namespace, t.deployment_environment, t.kind, t.status_code,
             t.status_message, t.start_time_unix_nano, t.end_time_unix_nano, t.`timestamp`
      FROM #{spans_table} t
      WHERE t.trace_id IN (
          SELECT trace_id FROM #{spans_table}
          WHERE created_at > #{literal(from)} AND created_at <= #{literal(to)}
            AND `timestamp` >= #{literal(candidate_floor)}
        )
        AND t.`timestamp` >= #{literal(candidate_floor)}
        AND t.`timestamp` >= #{literal(retention_floor)}
    ),
    roots AS (
      SELECT * FROM (
        SELECT c.*, ROW_NUMBER() OVER (
          PARTITION BY trace_id
          ORDER BY (parent_span_id IS NULL) DESC, start_time_unix_nano ASC NULLS LAST, span_id ASC
        ) AS rn
        FROM candidates c
      ) ranked
      WHERE rn = 1
    ),
    aggregated AS (
      SELECT
        trace_id,
        MAX(`timestamp`) AS ts,
        MIN(start_time_unix_nano) AS start_ns,
        MAX(end_time_unix_nano) AS end_ns,
        CASE WHEN COUNT(service_name) = 0 THEN NULL
          ELSE array_sort(array_distinct(array_filter(
            x -> x IS NOT NULL AND length(x) <= #{@max_service_set_name_bytes},
            array_agg(service_name)
          )))
        END AS service_set,
        COUNT(*) AS span_count,
        SUM(CASE WHEN status_code = 2 THEN 1 ELSE 0 END) AS error_count
      FROM candidates
      GROUP BY trace_id
    )
    SELECT
      a.trace_id, a.ts, r.span_id, r.name, r.service_name,
      COALESCE(r.service_namespace, ''), COALESCE(r.deployment_environment, ''), r.kind,
      a.start_ns, a.end_ns, CAST(a.end_ns - a.start_ns AS DOUBLE) / 1000000.0,
      r.status_code, r.status_message, a.service_set, a.span_count, a.error_count,
      #{literal(now)}
    FROM aggregated a
    JOIN roots r ON r.trace_id = a.trace_id
    """
  end

  # `selector` is the WHERE clause, over the span table, of the selected spans.
  defp build(selector, floor_date, retention_days, now, opts) do
    ctx = %{
      selector: selector,
      floor_date: floor_date,
      retention_floor: DateTime.shift(now, day: -retention_days),
      now: now,
      created_at: Keyword.get_lazy(opts, :created_at, &batch_stamp/0),
      opts: opts
    }

    check_bounds? = Keyword.get(opts, :check_bounds, true)

    with {:ok, bounds} <- bounds(ctx) do
      case bounds do
        :none ->
          {:ok, 0}

        bounds ->
          with {:ok, result} <- run(insert_sql(ctx, bounds), ctx.opts),
               :ok <- if(check_bounds?, do: covered(ctx, bounds), else: :ok),
               do: {:ok, result.num_rows || 0}
      end
    end
  end

  # The dates of the selected spans and their exact time range, or :none
  # when nothing is selected. The write is bounded by the dates, date by
  # date, so a span far from the others does not widen its read to the days
  # between; the check after the write holds the selection to the dates and
  # the time range. The date of `from - H`, the earliest a candidate can be stamped,
  # is always among the dates, so a span stamped that early that arrives on
  # a date the read did not see is still written.
  #
  # A selected span on date d is owned by a row whose day is d - 1, d or
  # d + 1 (H is under a day), and a candidate row is on d. A written row's
  # spans therefore lie on d - 2 to d + 2, and the rows that can own one of
  # those are on d - 3 to d + 3.
  defp bounds(ctx) do
    dates_sql = """
    WITH cand AS (#{candidates_sql(ctx)})
    SELECT date_trunc('day', `timestamp`), MIN(`timestamp`), MAX(`timestamp`) FROM cand
    GROUP BY date_trunc('day', `timestamp`)
    """

    with {:ok, %{rows: rows}} <- run(dates_sql, ctx.opts) do
      days = Enum.map(rows, fn [day, lo, hi] -> {to_datetime(day), lo, hi} end)

      case days do
        [] ->
          {:ok, :none}

        days ->
          {:ok,
           %{
             dates:
               days
               |> Enum.map(&DateTime.to_date(elem(&1, 0)))
               |> then(&Enum.uniq([ctx.floor_date | &1]))
               |> Enum.sort(Date),
             lo: days |> Enum.map(&to_datetime(elem(&1, 1))) |> Enum.min(DateTime),
             hi: days |> Enum.map(&to_datetime(elem(&1, 2))) |> Enum.max(DateTime)
           }}
      end
    end
  end

  # A selected span outside what the first read returned (another date, or
  # past its time range on the same date), which arrived in between, was
  # left out of the write; the run fails so the watermark holds.
  defp covered(ctx, bounds) do
    sql = """
    WITH cand AS (#{candidates_sql(ctx)})
    SELECT 1 FROM cand
    WHERE NOT (#{written_range(bounds)})
    LIMIT 1
    """

    with {:ok, %{rows: rows}} <- run(sql, ctx.opts) do
      if rows == [], do: :ok, else: {:error, :trace_summaries_bounds_missed}
    end
  end

  defp candidates_sql(ctx) do
    """
    SELECT trace_id, `timestamp` FROM #{spans(ctx.opts)}
    WHERE #{ctx.selector} AND `timestamp` >= #{literal(ctx.retention_floor)}
    """
  end

  # The write's selected spans, held to the dates the bounds were read from,
  # so every row it writes has its spans inside what the write reads. A
  # selected span on those dates but outside the time range read is written
  # too; the check after the write still fails the run for it, so the
  # watermark holds.
  defp candidates_sql(ctx, bounds) do
    candidates_sql(ctx) <> "  AND #{on_dates("`timestamp`", bounds.dates, 0)}\n"
  end

  defp written_range(bounds) do
    "#{on_dates("`timestamp`", bounds.dates, 0)} AND `timestamp` >= #{literal(bounds.lo)} " <>
      "AND `timestamp` <= #{literal(bounds.hi)}"
  end

  # `column` on a date within `spread` days of one of `dates`, as one range
  # per run of consecutive dates, so each range prunes to its partitions.
  defp on_dates(column, dates, spread) do
    dates
    |> Enum.flat_map(&Date.range(Date.add(&1, -spread), Date.add(&1, spread)))
    |> Enum.uniq()
    |> Enum.sort(Date)
    |> Enum.chunk_while(
      nil,
      fn
        date, nil ->
          {:cont, {date, date}}

        date, {first, last} ->
          if Date.diff(date, last) == 1,
            do: {:cont, {first, date}},
            else: {:cont, {first, last}, {date, date}}
      end,
      fn run -> {:cont, run, nil} end
    )
    |> Enum.map_join(" OR ", fn {first, last} ->
      "(#{column} >= #{literal(midnight(first))} AND " <>
        "#{column} < #{literal(midnight(Date.add(last, 1)))})"
    end)
    |> then(&"(#{&1})")
  end

  defp midnight(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  defp in_window(ts, day) do
    "#{ts} >= DATE_SUB(#{day}, INTERVAL #{h()} SECOND) " <>
      "AND #{ts} < DATE_ADD(#{day}, INTERVAL #{@day_seconds + h()} SECOND)"
  end

  # Every row's window is W(day) = [day - H, day + 1d + H) with 2H < 1d, so
  # only an immediate adjacent day (day - 1 or day + 1) can overlap it.
  # Comparing creation order (created_at, day) with the immediate predecessor
  # and successor via LAG/LEAD shrinks each row's window to its exact
  # pairwise-disjoint ownership interval [eff_lo, eff_hi). That eliminates
  # wide span-level ROW_NUMBER() sorts while preserving first-created-row
  # ownership semantics identically.
  defp disjoint_intervals_sql(source_cte, alias_name) do
    """
    SELECT
      #{alias_name}.trace_id,
      #{alias_name}.day,
      #{alias_name}.created_at,
      IF(
        #{alias_name}.prev_day = DATE_SUB(#{alias_name}.day, INTERVAL 1 DAY)
          AND #{alias_name}.prev_created_at <= #{alias_name}.created_at,
        DATE_ADD(#{alias_name}.day, INTERVAL #{h()} SECOND),
        DATE_SUB(#{alias_name}.day, INTERVAL #{h()} SECOND)
      ) AS eff_lo,
      IF(
        #{alias_name}.next_day = DATE_ADD(#{alias_name}.day, INTERVAL 1 DAY)
          AND #{alias_name}.next_created_at < #{alias_name}.created_at,
        DATE_ADD(#{alias_name}.day, INTERVAL #{@day_seconds - h()} SECOND),
        DATE_ADD(#{alias_name}.day, INTERVAL #{@day_seconds + h()} SECOND)
      ) AS eff_hi
    FROM (
      SELECT
        trace_id,
        day,
        created_at,
        LAG(day) OVER (PARTITION BY trace_id ORDER BY day ASC) AS prev_day,
        LAG(created_at) OVER (PARTITION BY trace_id ORDER BY day ASC) AS prev_created_at,
        LEAD(day) OVER (PARTITION BY trace_id ORDER BY day ASC) AS next_day,
        LEAD(created_at) OVER (PARTITION BY trace_id ORDER BY day ASC) AS next_created_at
      FROM #{source_cte}
    ) #{alias_name}
    """
  end

  # Encodes (parent_span_id IS NULL DESC, start_time_unix_nano ASC NULLS LAST,
  # span_id ASC) as a lexicographically comparable key for single-pass
  # min_by(named_struct(...), key) root selection, eliminating the separate
  # roots ROW_NUMBER() pass, MULTI_CAST, and final hash join.
  defp root_sort_key do
    """
    concat(
      IF(t.parent_span_id IS NULL, '0', '1'),
      IF(t.start_time_unix_nano IS NULL, '2', IF(t.start_time_unix_nano < 0, '0', '1')),
      IF(
        t.start_time_unix_nano IS NULL,
        '00000000000000000000',
        IF(
          t.start_time_unix_nano < 0,
          lpad(CAST((t.start_time_unix_nano + 9223372036854775807) + 1 AS VARCHAR), 20, '0'),
          lpad(CAST(t.start_time_unix_nano AS VARCHAR), 20, '0')
        )
      ),
      COALESCE(t.span_id, '')
    )
    """
  end

  defp insert_sql(ctx, bounds) do
    created_at = literal(ctx.created_at)
    spans_table = spans(ctx.opts)
    summaries_table = summaries(ctx.opts)

    """
    INSERT INTO #{summaries_table} (#{Enum.map_join(@summary_columns, ", ", &"`#{&1}`")})
    WITH cand AS (#{candidates_sql(ctx, bounds)}),
    existing AS (
      SELECT s.trace_id, s.day, s.created_at FROM #{summaries_table} s
      WHERE #{on_dates("s.day", bounds.dates, 3)}
        AND s.trace_id IN (SELECT trace_id FROM cand)
    ),
    unowned AS (
      SELECT c.trace_id, c.`timestamp` FROM cand c
      LEFT ANTI JOIN existing e ON e.trace_id = c.trace_id AND #{in_window("c.`timestamp`", "e.day")}
    ),
    anchor AS (
      SELECT trace_id, date_trunc('day', MIN(`timestamp`)) AS day FROM unowned GROUP BY trace_id
    ),
    fresh AS (
      SELECT trace_id, day FROM anchor
      UNION
      SELECT u.trace_id, date_trunc('day', u.`timestamp`) AS day
      FROM unowned u JOIN anchor a ON a.trace_id = u.trace_id
      WHERE NOT (#{in_window("u.`timestamp`", "a.day")})
    ),
    candidate_keys AS (
      SELECT trace_id, day, created_at FROM existing
      UNION ALL
      SELECT trace_id, day, #{created_at} AS created_at FROM fresh
    ),
    candidate_intervals AS (
      #{disjoint_intervals_sql("candidate_keys", "ck")}
    ),
    written AS (
      SELECT DISTINCT k.trace_id, k.day
      FROM cand c
      JOIN candidate_intervals k
        ON k.trace_id = c.trace_id
        AND c.`timestamp` >= k.eff_lo
        AND c.`timestamp` < k.eff_hi
    ),
    row_keys AS (
      SELECT trace_id, day, created_at FROM existing
      UNION ALL
      SELECT f.trace_id, f.day, #{created_at} AS created_at
      FROM fresh f LEFT SEMI JOIN written w ON w.trace_id = f.trace_id AND w.day = f.day
    ),
    written_intervals AS (
      #{disjoint_intervals_sql("row_keys", "rk")}
      LEFT SEMI JOIN written w ON w.trace_id = rk.trace_id AND w.day = rk.day
    ),
    aggregated AS (
      SELECT
        t.trace_id,
        wk.day AS owner_day,
        MIN(wk.created_at) AS created_at,
        MAX(t.`timestamp`) AS ts,
        MIN(t.start_time_unix_nano) AS start_ns,
        MAX(t.end_time_unix_nano) AS end_ns,
        min_by(
          named_struct(
            'span_id', t.span_id,
            'name', t.name,
            'service_name', t.service_name,
            'service_namespace', t.service_namespace,
            'deployment_environment', t.deployment_environment,
            'kind', t.kind,
            'status_code', t.status_code,
            'status_message', t.status_message
          ),
          #{root_sort_key()}
        ) AS root_span,
        CASE WHEN COUNT(t.service_name) = 0 THEN NULL
          ELSE array_sort(array_distinct(array_filter(
            x -> x IS NOT NULL AND length(x) <= #{@max_service_set_name_bytes},
            array_agg(t.service_name)
          )))
        END AS service_set,
        COUNT(*) AS span_count,
        SUM(CASE WHEN t.status_code = 2 THEN 1 ELSE 0 END) AS error_count
      FROM #{spans_table} t
      JOIN written_intervals wk
        ON wk.trace_id = t.trace_id
        AND t.`timestamp` >= wk.eff_lo
        AND t.`timestamp` < wk.eff_hi
      WHERE #{on_dates("t.`timestamp`", bounds.dates, 2)}
        AND t.`timestamp` >= #{literal(ctx.retention_floor)}
      GROUP BY t.trace_id, wk.day
    )
    SELECT
      a.trace_id, a.owner_day, a.ts,
      a.root_span.span_id, a.root_span.name, a.root_span.service_name,
      COALESCE(a.root_span.service_namespace, ''),
      COALESCE(a.root_span.deployment_environment, ''),
      a.root_span.kind,
      a.start_ns, a.end_ns, CAST(a.end_ns - a.start_ns AS DOUBLE) / 1000000.0,
      a.root_span.status_code, a.root_span.status_message, a.service_set, a.span_count,
      COALESCE(a.error_count, 0),
      #{literal(ctx.now)},
      a.created_at
    FROM aggregated a
    """
  end

  # A microsecond instant later than every earlier batch's in this process,
  # so rows of two batches never tie on creation order.
  defp batch_stamp do
    key = {__MODULE__, :batch_stamp}
    stamp = max(System.os_time(:microsecond), Process.get(key, 0) + 1)
    Process.put(key, stamp)
    DateTime.from_unix!(stamp, :microsecond)
  end

  defp h, do: @horizon_seconds

  defp spans(opts), do: Keyword.get_lazy(opts, :spans_table, fn -> Env.table("otel_traces") end)

  defp summaries(opts),
    do: Keyword.get_lazy(opts, :summaries_table, fn -> Env.table("otel_trace_summaries") end)

  # The `:layout` given, else read through an injected transport, else this
  # node's cached value.
  defp layout(opts) do
    case Keyword.fetch(opts, :layout) do
      {:ok, layout} -> {:ok, layout}
      :error -> TraceLayout.current(Keyword.take(opts, [:query]))
    end
  end

  # The spans ingested in `(from, to]` that are candidates on the layout.
  defp ingested_in(from, to, opts) do
    window = "created_at > #{literal(from)} AND created_at <= #{literal(to)}"

    case Keyword.get(opts, :layout, :legacy) do
      :partitioned ->
        window <>
          "\n  AND `timestamp` >= #{literal(candidate_floor(from))}" <> arrival_bound(opts)

      :legacy ->
        window <> "\n  AND `timestamp` >= #{literal(candidate_floor(to))}"
    end
  end

  defp arrival_bound(opts) do
    case Keyword.get(opts, :layout, :legacy) do
      :partitioned -> "\n  AND `timestamp` >= DATE_SUB(created_at, INTERVAL #{h()} SECOND)"
      :legacy -> ""
    end
  end

  defp candidate_floor(%DateTime{} = instant),
    do: DateTime.shift(instant, second: -@horizon_seconds)

  # A naive UTC DATETIME literal with microseconds.
  defp literal(%DateTime{} = instant) do
    naive = instant |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()
    {micros, _precision} = naive.microsecond
    fraction = micros |> Integer.to_string() |> String.pad_leading(6, "0")
    "'" <> Calendar.strftime(naive, "%Y-%m-%d %H:%M:%S") <> "." <> fraction <> "'"
  end

  defp run(sql, opts) do
    case Keyword.get(opts, :query) do
      query when is_function(query, 1) -> query.(sql)
      nil -> Query.execute(sql, Keyword.take(opts, [:timeout]))
    end
  end

  defp single([[value]]), do: value
  defp single(_rows), do: nil

  defp to_datetime(%DateTime{} = value), do: value
  defp to_datetime(%NaiveDateTime{} = value), do: DateTime.from_naive!(value, "Etc/UTC")

  defp to_datetime(value) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
      _ -> nil
    end
  end

  defp to_datetime(_value), do: nil
end
