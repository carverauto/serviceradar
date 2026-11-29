defmodule ServiceRadar.Analytics.StarRocks.TraceSummaries do
  @moduledoc """
  The warehouse half of `ServiceRadar.Jobs.RefreshTraceSummariesWorker`, and
  the one builder every warehouse trace summary row is written by.

  With StarRocks enabled, EventWriter writes spans to `otel_traces` in the
  warehouse only (`priv/starrocks/0022`), so trace summaries are derived there
  too, into the warehouse `otel_trace_summaries`. The worker keeps its
  ingest-time watermark and its advisory lock in CNPG, which is control-plane
  state, and calls this module for every statement that reads spans or writes
  summaries. The upgrade that partitions the trace tables
  (`ServiceRadar.Analytics.StarRocks.TraceTableMigration`) re-derives every
  summary with the same builder.

  ## Rows

  The summary table is partitioned by a stored `day` and keyed
  `(trace_id, day)` (OpenSpec `partition-starrocks-trace-tables`). `day` is
  the UTC date of the earliest span a row is created from and never changes
  afterwards, so a row never moves partition. A row with day `D` has the
  window `[D - H, D + 1 day + H)`, `H` being `horizon_seconds/0`. A span
  belongs to the live row of its trace with the greatest day whose window
  contains it; a row's aggregates are computed from its own spans only. A row
  left owning no span at or after its own day is retired: rewritten with
  `span_count = 0`, ignored when spans are assigned, and skipped by readers.
  Every live row therefore satisfies `day <= timestamp` and
  `date(timestamp - H) <= day`, which is what SRQL's partition bound relies
  on.

  ## The builder

  Its input is a set of selected spans. The live writer selects, as before,
  the spans ingested in its window whose `timestamp` is at or after the
  candidate floor (`H` before the window's end); the migration selects every
  span of one event-time day. One pass:

    1. reads the time range of the selected spans and the days of the live
       rows of their traces, so every later statement carries literal
       partition bounds;
    2. in one `INSERT`, creates a row for each trace that has a selected span
       no live row's window contains (day = the date of the earliest such
       span), assigns every span of every touched trace to the live row with
       the greatest containing day, and rewrites each of those rows from the
       spans it owns, retiring a row left with none at or after its day;
    3. checks for selected spans still unowned (a trace whose spans need more
       than one new row) and for rows it retired. A retired row's spans before
       its day become candidates of the next pass, which can only place them
       in rows of earlier days.

  Passes repeat until every candidate has a row; a run that has not converged
  after `@max_passes` fails, and the worker's watermark holds. Each pass
  rewrites every row of the touched traces, so a re-run is an upsert of the
  same values.

  A span ingested after the candidate floor has passed its timestamp is not
  selected and does not update its row by itself, as before; it counts in its
  row when that row is next rewritten. Spans older than the warehouse traces
  retention never enter a summary.

  StarRocks evaluates `NOW()` in the Frontend's time zone while the tables hold
  UTC, so every instant is passed in as a UTC literal.

  Callers may inject the transport with `:query`, the arity-1 seam the other
  warehouse readers use, and bound a statement with `:timeout` (ms). The
  migration names its own tables with `:spans_table` and `:summaries_table`
  (database-qualified).
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Query

  @horizon_seconds 14_400
  @day_seconds 86_400
  @max_service_set_name_bytes 1024
  @max_passes 8
  @srql_horizon_option "trace_summary_horizon_seconds"

  @summary_columns ~w(trace_id day timestamp root_span_id root_span_name root_service_name
                      root_service_namespace deployment_environment root_span_kind
                      start_time_unix_nano end_time_unix_nano duration_ms status_code
                      status_message service_set span_count error_count refreshed_at)

  @doc """
  The late-span horizon `H`, in seconds: the writer's candidate floor, and
  the slack of every summary row's window `[day - H, day + 1 day + H)`.

  This is the single definition. SRQL bounds the summary `day` partition with
  it (see `srql_options/0`), so neither SRQL nor web-ng holds a copy.

  Raising it is safe. Lowering it is not, while rows written under the larger
  value are retained: such a row can hold a span up to the old `H` past its
  day, outside the bound SRQL would then apply, and the list would drop it.
  """
  @spec horizon_seconds() :: pos_integer()
  def horizon_seconds, do: @horizon_seconds

  @doc "The translate option that passes `horizon_seconds/0` to SRQL's StarRocks summary queries."
  @spec srql_options() :: %{String.t() => pos_integer()}
  def srql_options, do: %{@srql_horizon_option => horizon_seconds()}

  @doc "Whether any span with a trace id was ingested in `(from, to]`."
  @spec any_ingested?(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def any_ingested?(from, to, opts \\ []) do
    sql = """
    SELECT 1 FROM #{spans(opts)}
    WHERE created_at > #{literal(from)} AND created_at <= #{literal(to)}
      AND `timestamp` >= #{literal(candidate_floor(to))}
    LIMIT 1
    """

    with {:ok, %{rows: rows}} <- run(sql, opts), do: {:ok, rows != []}
  end

  @doc """
  Whether any span was ingested after `watermark` (the trailing-refresh probe).

  The floor is anchored to `to` (the run's window end), the same anchor
  `any_ingested?/3` and `max_ingested_at/3` use to decide whether the
  watermark can advance, so this probe cannot disagree with them about a span
  that sits right at the candidate floor.
  """
  @spec ingested_after?(DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def ingested_after?(watermark, to, opts \\ []) do
    sql = """
    SELECT 1 FROM #{spans(opts)}
    WHERE created_at > #{literal(watermark)} AND `timestamp` >= #{literal(candidate_floor(to))}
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
  Summarizes the spans ingested in `(from, to]` at or after the candidate
  floor. `now` stamps `refreshed_at` and anchors the retention floor.
  Returns the rows written; the run has succeeded only when every selected
  span has a row.
  """
  @spec upsert(DateTime.t(), DateTime.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def upsert(from, to, retention_days, opts \\ []) do
    selector =
      "created_at > #{literal(from)} AND created_at <= #{literal(to)} " <>
        "AND `timestamp` >= #{literal(candidate_floor(to))}"

    build(selector, retention_days, opts)
  end

  @doc """
  Summarizes every span stamped on `day` (UTC), for the migration's
  event-time replay. Days are derived in ascending order, so a trace's
  earliest retained span creates its first row.
  """
  @spec derive_day(Date.t(), pos_integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def derive_day(%Date{} = day, retention_days, opts \\ []) do
    start = DateTime.new!(day, ~T[00:00:00], "Etc/UTC")
    finish = DateTime.shift(start, day: 1)

    build(
      "`timestamp` >= #{literal(start)} AND `timestamp` < #{literal(finish)}",
      retention_days,
      opts
    )
  end

  # `selector` is the WHERE clause, over the span table, of the selected
  # spans. Retired rows found along the way are carried from pass to pass.
  defp build(selector, retention_days, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    retention_floor = DateTime.shift(now, day: -retention_days)

    ctx = %{
      selector: selector,
      retention_floor: retention_floor,
      now: now,
      opts: opts
    }

    pass(ctx, [], 0, 1)
  end

  defp pass(_ctx, _retired, _written, passes) when passes > @max_passes,
    do: {:error, {:trace_summaries_not_converged, @max_passes}}

  defp pass(ctx, retired, written, passes) do
    with {:ok, bounds} <- bounds(ctx, retired) do
      case bounds do
        :none ->
          {:ok, written}

        bounds ->
          with {:ok, result} <- run(insert_sql(ctx, retired, bounds), ctx.opts),
               {:ok, unowned, newly_retired} <- leftovers(ctx, retired, bounds) do
            written = written + (result.num_rows || 0)

            if unowned == 0 and newly_retired == [] do
              {:ok, written}
            else
              pass(ctx, retired ++ newly_retired, written, passes + 1)
            end
          end
      end
    end
  end

  # The literal partition bounds of a pass, or :none when nothing is selected.
  #
  # Rows: a live row can hold a candidate when its day is later than
  # `lo - 1 day - H`, and a new row of a candidate's date can take spans from
  # a row whose day is later than `lo - 2 days - 2H`; the lookup starts there.
  # It has no upper bound: a touched row's spans are assigned against every
  # later row of its trace, since the greatest containing day owns a span,
  # and a later row left out would let an earlier one claim its spans. Spans:
  # every span of a touched row's window, from the earliest row day (or
  # candidate date) less H to the latest one plus a day and H. Two statements,
  # so both ranges reach StarRocks as literals and prune partitions.
  defp bounds(ctx, retired) do
    range_sql = """
    WITH cand AS (#{candidates_sql(ctx, retired)})
    SELECT MIN(`timestamp`), MAX(`timestamp`), COUNT(*) FROM cand
    """

    with {:ok, %{rows: [[lo, hi, n | _]]}} <- run(range_sql, ctx.opts) do
      if to_integer(n) == 0 do
        {:ok, :none}
      else
        lo = to_datetime(lo)
        hi = to_datetime(hi)
        row_lo = day_start(DateTime.shift(lo, second: -(2 * @day_seconds + 2 * h())))

        days_sql = """
        WITH cand AS (#{candidates_sql(ctx, retired)})
        SELECT MIN(s.day), MAX(s.day) FROM #{summaries(ctx.opts)} s
        WHERE s.span_count > 0
          AND s.day >= #{literal(row_lo)}
          AND s.trace_id IN (SELECT trace_id FROM cand)
        """

        with {:ok, %{rows: [[lo_day, hi_day | _]]}} <- run(days_sql, ctx.opts) do
          first_day = earliest([day_start(lo), to_datetime(lo_day)])
          last_day = latest([day_start(hi), to_datetime(hi_day)])

          {:ok,
           %{
             row_lo: row_lo,
             span_lo: DateTime.shift(first_day, second: -h()),
             span_hi: DateTime.shift(last_day, second: @day_seconds + h())
           }}
        end
      end
    end
  end

  # The selected spans, plus the spans a retired row held before its own day.
  defp candidates_sql(ctx, retired) do
    selected = """
    SELECT trace_id, span_id, `timestamp` FROM #{spans(ctx.opts)}
    WHERE #{ctx.selector} AND `timestamp` >= #{literal(ctx.retention_floor)}
    """

    case retired do
      [] ->
        selected

      retired ->
        days = Enum.map(retired, fn {_trace_id, day} -> day end)
        lo = DateTime.shift(Enum.min(days, DateTime), second: -h())
        hi = Enum.max(days, DateTime)

        rehomed =
          Enum.map_join(retired, " OR ", fn {trace_id, day} ->
            "(trace_id = #{string(trace_id)} AND `timestamp` >= #{literal(DateTime.shift(day, second: -h()))} " <>
              "AND `timestamp` < #{literal(day)})"
          end)

        selected <>
          """
          UNION ALL
          SELECT trace_id, span_id, `timestamp` FROM #{spans(ctx.opts)}
          WHERE `timestamp` >= #{literal(lo)} AND `timestamp` < #{literal(hi)}
            AND `timestamp` >= #{literal(ctx.retention_floor)}
            AND (#{rehomed})
          """
    end
  end

  # The trace's live rows, within the literal day range of this pass.
  defp live_rows_sql(ctx, bounds) do
    """
    SELECT s.trace_id, s.day FROM #{summaries(ctx.opts)} s
    WHERE s.span_count > 0
      AND s.day >= #{literal(bounds.row_lo)}
      AND s.trace_id IN (SELECT trace_id FROM cand)
    """
  end

  defp in_window(ts, day) do
    "#{ts} >= DATE_SUB(#{day}, INTERVAL #{h()} SECOND) " <>
      "AND #{ts} < DATE_ADD(#{day}, INTERVAL #{@day_seconds + h()} SECOND)"
  end

  @doc false
  def insert_sql(ctx, retired, bounds) do
    """
    INSERT INTO #{summaries(ctx.opts)} (#{Enum.map_join(@summary_columns, ", ", &"`#{&1}`")})
    WITH cand AS (#{candidates_sql(ctx, retired)}),
    live AS (#{live_rows_sql(ctx, bounds)}),
    unowned AS (
      SELECT c.trace_id, c.`timestamp` FROM cand c
      LEFT ANTI JOIN live l ON l.trace_id = c.trace_id AND #{in_window("c.`timestamp`", "l.day")}
    ),
    fresh AS (
      SELECT trace_id, date_trunc('day', MIN(`timestamp`)) AS day FROM unowned GROUP BY trace_id
    ),
    row_keys AS (
      SELECT trace_id, day FROM live
      UNION
      SELECT trace_id, day FROM fresh
    ),
    trace_spans AS (
      SELECT t.trace_id, t.span_id, t.parent_span_id, t.name, t.service_name,
             t.service_namespace, t.deployment_environment, t.kind, t.status_code,
             t.status_message, t.start_time_unix_nano, t.end_time_unix_nano, t.`timestamp`
      FROM #{spans(ctx.opts)} t
      WHERE t.`timestamp` >= #{literal(bounds.span_lo)} AND t.`timestamp` < #{literal(bounds.span_hi)}
        AND t.`timestamp` >= #{literal(ctx.retention_floor)}
        AND t.trace_id IN (SELECT trace_id FROM row_keys)
    ),
    owned AS (
      SELECT * FROM (
        SELECT t.*, k.day AS owner_day,
               ROW_NUMBER() OVER (
                 PARTITION BY t.trace_id, t.span_id, t.`timestamp` ORDER BY k.day DESC
               ) AS owner_rank
        FROM trace_spans t
        JOIN row_keys k ON k.trace_id = t.trace_id AND #{in_window("t.`timestamp`", "k.day")}
      ) ranked
      WHERE owner_rank = 1
    ),
    roots AS (
      SELECT * FROM (
        SELECT o.*, ROW_NUMBER() OVER (
          PARTITION BY trace_id, owner_day
          ORDER BY (parent_span_id IS NULL) DESC, start_time_unix_nano ASC NULLS LAST, span_id ASC
        ) AS root_rank
        FROM owned o
      ) ranked
      WHERE root_rank = 1
    ),
    aggregated AS (
      SELECT
        trace_id,
        owner_day,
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
      FROM owned
      GROUP BY trace_id, owner_day
    )
    SELECT
      k.trace_id, k.day, a.ts, r.span_id, r.name, r.service_name,
      COALESCE(r.service_namespace, ''), COALESCE(r.deployment_environment, ''), r.kind,
      a.start_ns, a.end_ns, CAST(a.end_ns - a.start_ns AS DOUBLE) / 1000000.0,
      r.status_code, r.status_message, a.service_set,
      CASE WHEN a.ts >= k.day THEN a.span_count ELSE 0 END,
      COALESCE(a.error_count, 0),
      #{literal(ctx.now)}
    FROM row_keys k
    LEFT JOIN aggregated a ON a.trace_id = k.trace_id AND a.owner_day = k.day
    LEFT JOIN roots r ON r.trace_id = k.trace_id AND r.owner_day = k.day
    """
  end

  # Candidates still without a live row, and the rows this run retired that
  # have not been carried into a pass yet.
  defp leftovers(ctx, retired, bounds) do
    unowned_sql = """
    WITH cand AS (#{candidates_sql(ctx, retired)}),
    live AS (#{live_rows_sql(ctx, bounds)})
    SELECT COUNT(*) FROM cand c
    LEFT ANTI JOIN live l ON l.trace_id = c.trace_id AND #{in_window("c.`timestamp`", "l.day")}
    """

    retired_sql = """
    SELECT trace_id, day FROM #{summaries(ctx.opts)}
    WHERE day >= #{literal(bounds.row_lo)}
      AND span_count = 0 AND refreshed_at = #{literal(ctx.now)}
    """

    with {:ok, %{rows: unowned_rows}} <- run(unowned_sql, ctx.opts),
         {:ok, %{rows: retired_rows}} <- run(retired_sql, ctx.opts) do
      known = MapSet.new(retired)

      newly_retired =
        for [trace_id, day] <- retired_rows,
            key = {to_string(trace_id), to_datetime(day)},
            not MapSet.member?(known, key),
            do: key

      {:ok, unowned_rows |> single() |> to_integer(), newly_retired}
    end
  end

  defp h, do: @horizon_seconds

  defp spans(opts), do: Keyword.get_lazy(opts, :spans_table, fn -> Env.table("otel_traces") end)

  defp summaries(opts),
    do: Keyword.get_lazy(opts, :summaries_table, fn -> Env.table("otel_trace_summaries") end)

  defp candidate_floor(%DateTime{} = instant),
    do: DateTime.shift(instant, second: -@horizon_seconds)

  defp day_start(%DateTime{} = instant),
    do: DateTime.new!(DateTime.to_date(instant), ~T[00:00:00], "Etc/UTC")

  defp earliest(values), do: values |> Enum.reject(&is_nil/1) |> Enum.min(DateTime)
  defp latest(values), do: values |> Enum.reject(&is_nil/1) |> Enum.max(DateTime)

  # A naive UTC DATETIME literal with microseconds.
  defp literal(%DateTime{} = instant) do
    naive = instant |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()
    {micros, _precision} = naive.microsecond
    fraction = micros |> Integer.to_string() |> String.pad_leading(6, "0")
    "'" <> Calendar.strftime(naive, "%Y-%m-%d %H:%M:%S") <> "." <> fraction <> "'"
  end

  # Trace ids come back from the warehouse; quote them for a literal list.
  defp string(value) do
    "'" <>
      (value |> to_string() |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"
  end

  defp run(sql, opts) do
    case Keyword.get(opts, :query) do
      query when is_function(query, 1) -> query.(sql)
      nil -> Query.execute(sql, Keyword.take(opts, [:timeout]))
    end
  end

  defp single([[value | _] | _]), do: value
  defp single(_rows), do: nil

  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(nil), do: 0
  defp to_integer(value), do: value |> to_string() |> String.to_integer()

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
