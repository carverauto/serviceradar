defmodule ServiceRadarWebNGWeb.Stats do
  @moduledoc """
  Unified interface for fetching dashboard stats from pre-computed CAGGs.

  This module provides high-level functions to fetch stats for dashboard cards.
  It uses the new `rollup_stats:<type>` SRQL pattern which queries pre-computed
  continuous aggregates instead of counting rows at query time.

  ## Usage

      # Fetch logs severity breakdown
      summary = Stats.logs_severity()
      # => %{total: 1234, fatal: 1, error: 23, warning: 100, info: 1000, debug: 110}

      # Fetch traces summary
      traces = Stats.traces_summary()
      # => %{total: 567, errors: 12, avg_duration_ms: 45.2, p95_duration_ms: 120.5}

      # Fetch services availability
      services = Stats.services_availability()
      # => %{total: 50, available: 48, unavailable: 2, availability_pct: 96.0}

  ## Architecture

  The Stats subsystem follows a layered pattern:

  1. **Query** (`Stats.Query`) - Raw SRQL query strings
  2. **Extract** (`Stats.Extract`) - Parse responses into typed structs
  3. **Compute** (`Stats.Compute`) - Derive percentages, rates, changes

  This module combines all layers for convenience.
  """

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.LogEventConsumers
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Repo, as: CoreRepo
  alias ServiceRadarWebNG.Repo
  alias ServiceRadarWebNGWeb.Stats.Compute
  alias ServiceRadarWebNGWeb.Stats.Extract
  alias ServiceRadarWebNGWeb.Stats.Query

  require Logger

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @type alerts_summary :: %{
          total: non_neg_integer(),
          open: non_neg_integer(),
          pending: non_neg_integer(),
          acknowledged: non_neg_integer(),
          resolved: non_neg_integer(),
          escalated: non_neg_integer(),
          suppressed: non_neg_integer()
        }

  @type events_summary :: %{
          total: non_neg_integer(),
          fatal: non_neg_integer(),
          critical: non_neg_integer(),
          high: non_neg_integer(),
          medium: non_neg_integer(),
          low: non_neg_integer(),
          informational: non_neg_integer()
        }

  @type metrics_summary :: Extract.metrics_red()

  @type anomaly_findings_summary :: Extract.anomaly_findings()

  @type logs_rollup_status :: %{
          healthy?: boolean(),
          rollup_present?: boolean(),
          raw_latest_timestamp: DateTime.t() | nil,
          raw_window_start_timestamp: DateTime.t() | nil,
          rollup_latest_bucket: DateTime.t() | nil,
          rollup_window_start_bucket: DateTime.t() | nil,
          lag_seconds: non_neg_integer() | nil,
          coverage_gap_seconds: non_neg_integer() | nil,
          messages: [String.t()]
        }

  @type trace_rollup_status :: %{
          healthy?: boolean(),
          summary_table_present?: boolean(),
          traces_rollup_present?: boolean(),
          raw_latest_timestamp: DateTime.t() | nil,
          summary_latest_timestamp: DateTime.t() | nil,
          rollup_latest_bucket: DateTime.t() | nil,
          summary_lag_seconds: non_neg_integer() | nil,
          rollup_lag_seconds: non_neg_integer() | nil,
          messages: [String.t()]
        }

  @doc """
  Fetch logs severity stats using the rollup_stats pattern.

  Returns aggregated counts by severity level from the pre-computed CAGG.

  ## Options

    * `:time` - Time range filter (default: "last_24h")
    * `:service_name` - Filter by OTel service: a list of exact names (the
      rollup's list filter), or one pattern string (optional)
    * `:srql_module` - SRQL module to use (default from config)

  ## Examples

      Stats.logs_severity()
      Stats.logs_severity(time: "last_1h")
      Stats.logs_severity(service_name: ["checkout", "billing"])
  """
  @spec logs_severity(keyword()) :: Extract.logs_severity()
  def logs_severity(opts \\ []) do
    case logs_severity_result(opts) do
      {:ok, stats} -> stats
      {:error, _reason} -> Extract.empty_logs_severity()
    end
  end

  @doc """
  Fetch logs severity stats while preserving rollup failures.

  Pane code should use this variant when it can surface an unavailable rollup
  to the operator. `logs_severity/1` retains the zero-map compatibility contract
  for callers that cannot render a degraded state yet.
  """
  @spec logs_severity_result(keyword()) ::
          {:ok, Extract.logs_severity()} | {:error, term()}
  def logs_severity_result(opts \\ []) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)
    query = Query.logs_severity(opts)

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [%{} | _]}} = response ->
        {:ok, Extract.logs_severity(response)}

      {:ok, response} ->
        Logger.warning("Logs severity rollup returned an invalid response",
          response: inspect(response, limit: 10)
        )

        {:error, :invalid_rollup_response}

      {:error, reason} ->
        Logger.warning("Logs severity rollup is unavailable", reason: inspect(reason, limit: 10))
        {:error, reason}
    end
  end

  @doc """
  Check whether the log severity aggregate exists, is current with raw ingest,
  and covers the 24-hour window displayed by the cards.
  """
  @spec logs_rollup_status(keyword()) :: logs_rollup_status()
  def logs_rollup_status(opts \\ []) do
    case Application.get_env(:serviceradar_web_ng, :logs_rollup_status_fun) do
      status_fun when is_function(status_fun, 0) ->
        status_fun.()

      _ ->
        case Readers.backend(:logs) do
          :starrocks ->
            starrocks_logs_rollup_status(opts)

          :cnpg ->
            if(repo_started?(), do: do_logs_rollup_status(opts), else: empty_logs_rollup_status())
        end
    end
  end

  defp starrocks_logs_rollup_status(opts) do
    stale_threshold_seconds =
      Keyword.get(opts, :stale_threshold_seconds, logs_rollup_stale_threshold_seconds())

    coverage_grace_seconds = Keyword.get(opts, :coverage_grace_seconds, 5 * 60)

    case LogEventConsumers.logs_window_bounds(Keyword.take(opts, [:query])) do
      {:ok, %{latest: latest, earliest: earliest}} ->
        assess_logs_rollup_status(
          rollup_present?: true,
          raw_latest_timestamp: latest,
          raw_window_start_timestamp: earliest,
          rollup_latest_bucket: latest,
          rollup_window_start_bucket: earliest,
          stale_threshold_seconds: stale_threshold_seconds,
          coverage_grace_seconds: coverage_grace_seconds
        )

      {:error, _reason} ->
        empty_logs_rollup_status()
        |> Map.put(:healthy?, false)
        |> Map.put(:messages, ["Log severity rollup health could not be verified."])
    end
  end

  defp do_logs_rollup_status(opts) do
    stale_threshold_seconds =
      Keyword.get(opts, :stale_threshold_seconds, logs_rollup_stale_threshold_seconds())

    coverage_grace_seconds = Keyword.get(opts, :coverage_grace_seconds, 5 * 60)
    rollup_present? = logs_rollup_exists?()
    raw_latest_timestamp = raw_logs_latest_timestamp()
    raw_window_start_timestamp = raw_logs_window_start_timestamp()

    rollup_latest_bucket =
      if rollup_present?, do: logs_rollup_latest_bucket()

    rollup_window_start_bucket =
      if rollup_present?, do: logs_rollup_window_start_bucket()

    assess_logs_rollup_status(
      rollup_present?: rollup_present?,
      raw_latest_timestamp: raw_latest_timestamp,
      raw_window_start_timestamp: raw_window_start_timestamp,
      rollup_latest_bucket: rollup_latest_bucket,
      rollup_window_start_bucket: rollup_window_start_bucket,
      stale_threshold_seconds: stale_threshold_seconds,
      coverage_grace_seconds: coverage_grace_seconds
    )
  rescue
    error ->
      Logger.warning("logs rollup health verification failed: #{Exception.message(error)}")

      empty_logs_rollup_status()
      |> Map.put(:healthy?, false)
      |> Map.put(:messages, ["Log severity rollup health could not be verified."])
  end

  @doc false
  @spec assess_logs_rollup_status(keyword()) :: logs_rollup_status()
  def assess_logs_rollup_status(opts) do
    rollup_present? = Keyword.get(opts, :rollup_present?, false)
    raw_latest_timestamp = Keyword.get(opts, :raw_latest_timestamp)
    raw_window_start_timestamp = Keyword.get(opts, :raw_window_start_timestamp)
    rollup_latest_bucket = Keyword.get(opts, :rollup_latest_bucket)
    rollup_window_start_bucket = Keyword.get(opts, :rollup_window_start_bucket)
    stale_threshold_seconds = Keyword.get(opts, :stale_threshold_seconds, 15 * 60)
    coverage_grace_seconds = Keyword.get(opts, :coverage_grace_seconds, 5 * 60)

    lag_seconds = lag_seconds(raw_latest_timestamp, rollup_latest_bucket)
    coverage_gap_seconds = lag_seconds(rollup_window_start_bucket, raw_window_start_timestamp)

    messages =
      []
      |> maybe_add_message(
        not rollup_present?,
        "Missing log severity rollup: platform.logs_severity_stats_5m."
      )
      |> maybe_add_message(
        raw_latest_timestamp && rollup_present? && is_nil(rollup_latest_bucket),
        "Log severity rollup is empty while raw logs exist."
      )
      |> maybe_add_message(
        stale?(lag_seconds, stale_threshold_seconds),
        "Log severity rollup lags raw logs by #{format_lag(lag_seconds)}."
      )
      |> maybe_add_message(
        raw_window_start_timestamp && rollup_present? && is_nil(rollup_window_start_bucket),
        "Log severity rollup has not populated the 24-hour card window."
      )
      |> maybe_add_message(
        stale?(coverage_gap_seconds, coverage_grace_seconds),
        "Log severity rollup is missing #{format_lag(coverage_gap_seconds)} from the 24-hour card window."
      )

    %{
      healthy?: messages == [],
      rollup_present?: rollup_present?,
      raw_latest_timestamp: raw_latest_timestamp,
      raw_window_start_timestamp: raw_window_start_timestamp,
      rollup_latest_bucket: rollup_latest_bucket,
      rollup_window_start_bucket: rollup_window_start_bucket,
      lag_seconds: lag_seconds,
      coverage_gap_seconds: coverage_gap_seconds,
      messages: messages
    }
  end

  @doc """
  Fetch overall alert status counts from the alerts table.

  This summary intentionally ignores pagination so alert overview cards reflect
  the full retained alert set rather than the currently visible page slice.
  """
  @spec alerts_summary(keyword()) :: alerts_summary()
  def alerts_summary(_opts \\ []) do
    query =
      from(a in "alerts",
        select: %{
          total: count(),
          pending: fragment("COUNT(*) FILTER (WHERE ? = 'pending')", a.status),
          acknowledged: fragment("COUNT(*) FILTER (WHERE ? = 'acknowledged')", a.status),
          resolved: fragment("COUNT(*) FILTER (WHERE ? = 'resolved')", a.status),
          escalated: fragment("COUNT(*) FILTER (WHERE ? = 'escalated')", a.status),
          suppressed: fragment("COUNT(*) FILTER (WHERE ? = 'suppressed')", a.status)
        }
      )

    case Repo.one(query) do
      %{total: _} = summary ->
        counts = %{
          total: to_int(summary.total),
          pending: to_int(summary.pending),
          acknowledged: to_int(summary.acknowledged),
          resolved: to_int(summary.resolved),
          escalated: to_int(summary.escalated),
          suppressed: to_int(summary.suppressed)
        }

        Map.put(counts, :open, open_alert_count(counts))

      _ ->
        empty_alerts_summary()
    end
  rescue
    _ -> empty_alerts_summary()
  end

  @doc """
  Count open alerts (`pending`, `acknowledged`, or `escalated`), matching
  `ServiceRadar.Monitoring.Alert`'s `:active` action.
  """
  @spec open_alert_count(map()) :: non_neg_integer()
  def open_alert_count(summary) when is_map(summary) do
    to_int(Map.get(summary, :pending, 0)) +
      to_int(Map.get(summary, :acknowledged, 0)) +
      to_int(Map.get(summary, :escalated, 0))
  end

  @doc """
  Fetch traces summary stats using the rollup_stats pattern.

  Returns aggregated trace metrics from the pre-computed CAGG.

  ## Options

    * `:time` - Time range filter (default: "last_24h")
    * `:service_name` - Filter by OTel service: a list of exact names (the
      rollup's list filter), or one pattern string (optional)
    * `:srql_module` - SRQL module to use (default from config)

  ## Examples

      Stats.traces_summary()
      Stats.traces_summary(time: "last_6h")
      Stats.traces_summary(service_name: ["checkout"])
  """
  @spec traces_summary(keyword()) :: Extract.traces_summary()
  def traces_summary(opts \\ []) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)
    query = Query.traces_summary(opts)

    query
    |> srql_module.query(%{scope: scope})
    |> Extract.traces_summary()
  end

  @doc """
  Fetch span RED (rate/errors/duration) stats using the rollup_stats pattern.

  Backs the metrics stat cards. Uses the `spans_red_1h` CAGG computed over ALL
  spans, so totals/percentiles are unbiased (unlike the slow-sample-only
  `otel_metrics` rows). This is intentionally rollup-only: stat cards should
  not fall back to raw row scans on page load.

  ## Options

    * `:time` - Time range filter (default: "last_24h")
    * `:service_name` - Filter by OTel service: a list of exact names (the
      rollup's list filter), or one pattern string (optional)
    * `:srql_module` - SRQL module to use (default from config)

  ## Examples

      Stats.metrics_summary()
      Stats.metrics_summary(time: "last_6h")
      Stats.metrics_summary(service_name: ["checkout"])
  """
  @spec metrics_summary(keyword()) :: metrics_summary()
  def metrics_summary(opts \\ []) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)
    query = Query.metrics_red(opts)

    query
    |> srql_module.query(%{scope: scope})
    |> Extract.metrics_red()
  end

  @doc """
  Count the OTel services that reported `signal` in the window, from the
  service catalog (`in:otel_services`), not from telemetry.

  ## Options

    * `:time` - Time range filter (default: "last_24h")
    * `:service_name` - Narrow to a list of exact names (optional)
    * `:scope`, `:srql_module`
  """
  @spec otel_service_count(String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def otel_service_count(signal, opts \\ []) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)

    signal
    |> Query.otel_service_count(opts)
    |> srql_module.query(%{scope: scope})
    |> Extract.count_total()
  end

  @doc """
  Count the traces that touch any of `names` (a participating span, not only
  the root) and how many of them carry an error, from `in:otel_trace_summaries`.
  See `Query.trace_summary_counts/2` for why the rollup cannot answer this.

  ## Options

    * `:time` - Time range filter (default: "last_24h"); pass the list's window
    * `:scope`, `:srql_module`
  """
  @spec trace_summary_counts([String.t()], keyword()) ::
          {:ok, %{total: non_neg_integer(), errors: non_neg_integer()}} | {:error, term()}
  def trace_summary_counts(names, opts \\ []) when is_list(names) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)
    {total_query, errors_query} = Query.trace_summary_counts(names, opts)

    with {:ok, total} <- total_query |> srql_module.query(%{scope: scope}) |> Extract.count_total(),
         {:ok, errors} <- errors_query |> srql_module.query(%{scope: scope}) |> Extract.count_total() do
      {:ok, %{total: total, errors: errors}}
    end
  end

  @doc """
  Fetch anomaly detection finding and at-risk capacity forecast counts.

  Uses the events `rollup_stats:anomaly_findings` SRQL path so UI cards share a
  stable backend query contract instead of scanning page results.
  """
  @spec anomaly_findings_summary(keyword()) :: anomaly_findings_summary()
  def anomaly_findings_summary(opts \\ []) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)
    query = Query.anomaly_findings(opts)

    query
    |> srql_module.query(%{scope: scope})
    |> Extract.anomaly_findings()
  end

  @doc """
  Fetch services availability stats using the rollup_stats pattern.

  Returns aggregated availability metrics from the pre-computed CAGG.

  ## Options

    * `:time` - Time range filter (default: "last_24h")
    * `:service_name` - Filter by service name (optional)
    * `:service_type` - Filter by service type (optional)
    * `:srql_module` - SRQL module to use (default from config)

  ## Examples

      Stats.services_availability()
      Stats.services_availability(time: "last_12h")
      Stats.services_availability(service_type: "grpc")
  """
  @spec services_availability(keyword()) :: Extract.services_availability()
  def services_availability(opts \\ []) do
    srql_module = Keyword.get(opts, :srql_module, default_srql_module())
    scope = Keyword.get(opts, :scope)
    query = Query.services_availability(opts)

    query
    |> srql_module.query(%{scope: scope})
    |> Extract.services_availability()
  end

  @doc """
  Fetch traces summary with computed derived values.

  Returns the base summary stats plus computed error rate and successful count.

  ## Options

  Same as `traces_summary/1`.

  ## Examples

      Stats.traces_summary_with_computed()
      # => %{
      #   total: 567,
      #   errors: 12,
      #   avg_duration_ms: 45.2,
      #   p95_duration_ms: 120.5,
      #   error_rate: 2.1,
      #   successful: 555
      # }
  """
  @spec traces_summary_with_computed(keyword()) :: map()
  def traces_summary_with_computed(opts \\ []) do
    summary = traces_summary(opts)

    summary
    |> Map.put(:error_rate, Compute.traces_error_rate(summary))
    |> Map.put(:successful, Compute.traces_successful(summary))
  end

  @doc """
  Fetch logs severity with computed percentages.

  Returns the base severity counts plus computed percentages for each level.

  ## Options

  Same as `logs_severity/1`.
  """
  @spec logs_severity_with_percentages(keyword()) :: map()
  def logs_severity_with_percentages(opts \\ []) do
    stats = logs_severity(opts)
    percentages = Compute.logs_severity_percentages(stats)
    Map.merge(stats, percentages)
  end

  @doc """
  Check whether the trace summary table and trace rollup backing the UI are
  present and reasonably fresh compared to raw trace ingest.
  """
  @spec trace_rollup_status(keyword()) :: trace_rollup_status()
  def trace_rollup_status(opts \\ []) do
    case Readers.backend(:otel_traces) do
      :starrocks ->
        starrocks_trace_rollup_status(opts)

      :cnpg ->
        if repo_started?(), do: do_trace_rollup_status(opts), else: empty_trace_rollup_status()
    end
  end

  # With the warehouse enabled the spans, their summaries and the rollup all
  # live there (priv/starrocks/0022), and the CNPG relations stop receiving
  # rows. A probe error (connectivity blip, query timeout) cannot tell a
  # missing relation apart from an unreachable one, so it reports as unknown
  # health rather than a missing relation. All three probes use the same
  # open-ended window starting one day ago. When no spans qualify, there is
  # no raw freshness mark to compare. The timestamp cutoff prunes otel_traces
  # partitions. The rollup probe also filters on `day`, the partition key of
  # traces_stats_5m, because the `bucket` cutoff alone cannot prune partitions.
  defp starrocks_trace_rollup_status(opts) do
    threshold_seconds =
      Keyword.get(opts, :stale_threshold_seconds, trace_rollup_stale_threshold_seconds())

    query = Keyword.get(opts, :query, &StarRocksQuery.execute/1)
    since = DateTime.shift(DateTime.utc_now(), day: -1)
    cutoff = warehouse_instant(since)
    rollup_day = " AND `day` >= '#{Date.to_iso8601(DateTime.to_date(since))} 00:00:00'"

    with {:ok, raw} <- warehouse_latest(query, "otel_traces", "timestamp", cutoff),
         {:ok, summary} <-
           warehouse_latest(
             query,
             "otel_trace_summaries",
             "timestamp",
             cutoff,
             summary_day_bound(trace_layout(opts), since)
           ),
         {:ok, rollup} <-
           warehouse_latest(query, "traces_stats_5m", "bucket", cutoff, rollup_day) do
      assess_trace_rollup_status(
        backend: :starrocks,
        summary_table_present?: true,
        traces_rollup_present?: true,
        raw_latest_timestamp: raw,
        summary_latest_timestamp: summary,
        rollup_latest_bucket: rollup,
        stale_threshold_seconds: threshold_seconds
      )
    else
      {:error, reason} ->
        Logger.warning("trace rollup probe failed: #{inspect(reason, limit: 10)}")
        empty_trace_rollup_status()
    end
  rescue
    error ->
      Logger.warning("trace rollup health verification failed: #{Exception.message(error)}")

      empty_trace_rollup_status()
  end

  # On the partitioned trace layout summaries are partitioned on a fixed `day`,
  # and every row satisfies `date(timestamp - H) <= day`, so the bound below
  # drops no row the `timestamp` cutoff keeps while pruning older partitions.
  # The legacy summary table has no `day` column; a layout that cannot be read
  # is treated as legacy, whose probe is valid on both.
  defp summary_day_bound(:partitioned, since) do
    first_day = since |> DateTime.shift(second: -TraceSummaries.horizon_seconds()) |> DateTime.to_date()
    " AND `day` >= '#{Date.to_iso8601(first_day)} 00:00:00'"
  end

  defp summary_day_bound(_layout, _since), do: ""

  defp trace_layout(opts) do
    result =
      case Keyword.fetch(opts, :query) do
        {:ok, query} -> TraceLayout.current(query: query)
        :error -> TraceLayout.current()
      end

    case result do
      {:ok, layout} -> layout
      {:error, _reason} -> :legacy
    end
  end

  # The top-1 query lets StarRocks use a TopN runtime filter to skip segments
  # whose zone maps rule out a newer value. The cutoff excludes NULLs, and an
  # empty result maps to nil, preserving the mark returned by MAX.
  defp warehouse_latest(query, table, column, cutoff, partition_predicate \\ "") do
    sql =
      "SELECT `#{column}` FROM #{StarRocksEnv.table(table)} " <>
        "WHERE `#{column}` >= '#{cutoff}'#{partition_predicate} " <>
        "ORDER BY `#{column}` DESC LIMIT 1"

    case query.(sql) do
      {:ok, %{rows: [[value]]}} -> {:ok, warehouse_datetime(value)}
      {:ok, _result} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  # StarRocks holds naive UTC and evaluates NOW() in the Frontend's zone, so
  # bounds are passed as UTC literals.
  defp warehouse_instant(%DateTime{} = instant) do
    instant |> DateTime.to_naive() |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_string()
  end

  defp warehouse_datetime(value) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
      _ -> nil
    end
  end

  defp warehouse_datetime(value), do: normalize_datetime(value)

  defp do_trace_rollup_status(opts) do
    threshold_seconds =
      Keyword.get(opts, :stale_threshold_seconds, trace_rollup_stale_threshold_seconds())

    summary_table_present? = relation_exists?("platform.otel_trace_summaries")
    traces_rollup_present? = traces_rollup_exists?()
    raw_latest_timestamp = raw_traces_latest_timestamp()

    summary_latest_timestamp =
      if summary_table_present? do
        trace_summaries_latest_timestamp()
      end

    rollup_latest_bucket =
      if traces_rollup_present? do
        traces_rollup_latest_bucket()
      end

    assess_trace_rollup_status(
      summary_table_present?: summary_table_present?,
      traces_rollup_present?: traces_rollup_present?,
      raw_latest_timestamp: raw_latest_timestamp,
      summary_latest_timestamp: summary_latest_timestamp,
      rollup_latest_bucket: rollup_latest_bucket,
      stale_threshold_seconds: threshold_seconds
    )
  rescue
    error ->
      Logger.warning("trace rollup health verification failed: #{Exception.message(error)}")

      empty_trace_rollup_status()
  end

  @doc false
  @spec assess_trace_rollup_status(keyword()) :: trace_rollup_status()
  def assess_trace_rollup_status(opts) do
    backend = Keyword.get(opts, :backend, :cnpg)
    summary_table_present? = Keyword.get(opts, :summary_table_present?, false)
    traces_rollup_present? = Keyword.get(opts, :traces_rollup_present?, false)
    raw_latest_timestamp = Keyword.get(opts, :raw_latest_timestamp)
    summary_latest_timestamp = Keyword.get(opts, :summary_latest_timestamp)
    rollup_latest_bucket = Keyword.get(opts, :rollup_latest_bucket)
    stale_threshold_seconds = Keyword.get(opts, :stale_threshold_seconds, 1800)

    summary_lag_seconds = lag_seconds(raw_latest_timestamp, summary_latest_timestamp)
    rollup_lag_seconds = lag_seconds(raw_latest_timestamp, rollup_latest_bucket)

    messages =
      []
      |> maybe_add_message(not summary_table_present?, missing_summary_table_message(backend))
      |> maybe_add_message(not traces_rollup_present?, missing_traces_rollup_message(backend))
      |> maybe_add_message(
        raw_latest_timestamp && summary_table_present? && is_nil(summary_latest_timestamp),
        "Trace summaries are empty while raw traces exist."
      )
      |> maybe_add_message(
        raw_latest_timestamp && traces_rollup_present? && is_nil(rollup_latest_bucket),
        "Trace rollup is empty while raw traces exist."
      )
      |> maybe_add_message(
        stale?(summary_lag_seconds, stale_threshold_seconds),
        "Trace summaries lag raw traces by #{format_lag(summary_lag_seconds)}."
      )
      |> maybe_add_message(
        stale?(rollup_lag_seconds, stale_threshold_seconds),
        "Trace rollup lags raw traces by #{format_lag(rollup_lag_seconds)}."
      )

    %{
      healthy?: messages == [],
      summary_table_present?: summary_table_present?,
      traces_rollup_present?: traces_rollup_present?,
      raw_latest_timestamp: raw_latest_timestamp,
      summary_latest_timestamp: summary_latest_timestamp,
      rollup_latest_bucket: rollup_latest_bucket,
      summary_lag_seconds: summary_lag_seconds,
      rollup_lag_seconds: rollup_lag_seconds,
      messages: messages
    }
  end

  defp missing_summary_table_message(:starrocks), do: "Missing trace summary table: otel_trace_summaries."

  defp missing_summary_table_message(_backend), do: "Missing trace summary table: platform.otel_trace_summaries."

  defp missing_traces_rollup_message(:starrocks), do: "Missing trace rollup: traces_stats_5m materialized view."

  defp missing_traces_rollup_message(_backend), do: "Missing trace rollup: platform.traces_stats_5m continuous aggregate."

  # Re-export empty defaults for convenience
  defdelegate empty_logs_severity(), to: Extract
  defdelegate empty_traces_summary(), to: Extract
  defdelegate empty_services_availability(), to: Extract

  @spec empty_alerts_summary() :: alerts_summary()
  def empty_alerts_summary do
    %{total: 0, open: 0, pending: 0, acknowledged: 0, resolved: 0, escalated: 0, suppressed: 0}
  end

  @spec empty_events_summary() :: events_summary()
  def empty_events_summary do
    %{total: 0, fatal: 0, critical: 0, high: 0, medium: 0, low: 0, informational: 0}
  end

  @spec empty_metrics_summary() :: metrics_summary()
  defdelegate empty_metrics_summary(), to: Extract, as: :empty_metrics_red

  @spec empty_anomaly_findings_summary() :: anomaly_findings_summary()
  defdelegate empty_anomaly_findings_summary(), to: Extract, as: :empty_anomaly_findings

  @spec empty_trace_rollup_status() :: trace_rollup_status()
  def empty_trace_rollup_status do
    %{
      healthy?: true,
      summary_table_present?: true,
      traces_rollup_present?: true,
      raw_latest_timestamp: nil,
      summary_latest_timestamp: nil,
      rollup_latest_bucket: nil,
      summary_lag_seconds: nil,
      rollup_lag_seconds: nil,
      messages: []
    }
  end

  @spec empty_logs_rollup_status() :: logs_rollup_status()
  def empty_logs_rollup_status do
    %{
      healthy?: true,
      rollup_present?: true,
      raw_latest_timestamp: nil,
      raw_window_start_timestamp: nil,
      rollup_latest_bucket: nil,
      rollup_window_start_bucket: nil,
      lag_seconds: nil,
      coverage_gap_seconds: nil,
      messages: []
    }
  end

  # Get the configured SRQL module
  defp default_srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp relation_exists?(relation_name) when is_binary(relation_name) do
    case SQL.query(CoreRepo, "SELECT to_regclass($1) IS NOT NULL", [relation_name]) do
      {:ok, %{rows: [[value]]}} -> value == true
      _ -> false
    end
  end

  # ServiceRadarWebNG.Repo is a defdelegate shim and never a registered
  # process; the actual repo process is ServiceRadar.Repo. Checking the shim
  # name made this guard permanently false and silently disabled every
  # caller (the metrics cards were hardwired to zero for that reason).
  defp repo_started?, do: is_pid(Process.whereis(CoreRepo))

  defp logs_rollup_exists? do
    case SQL.query(
           CoreRepo,
           """
           SELECT EXISTS(
             SELECT 1
             FROM timescaledb_information.continuous_aggregates
             WHERE view_schema = 'platform' AND view_name = 'logs_severity_stats_5m'
           )
           """,
           []
         ) do
      {:ok, %{rows: [[value]]}} -> value == true
      _ -> false
    end
  end

  defp raw_logs_latest_timestamp do
    case SQL.query(
           CoreRepo,
           "SELECT max(timestamp) FROM logs WHERE timestamp >= now() - INTERVAL '24 hours'",
           []
         ) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  defp raw_logs_window_start_timestamp do
    case SQL.query(
           CoreRepo,
           """
           SELECT timestamp
           FROM logs
           WHERE timestamp >= now() - INTERVAL '24 hours'
           ORDER BY timestamp ASC
           LIMIT 1
           """,
           []
         ) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  # A rollup row covers [bucket, bucket + 5 minutes). Compare the bucket against
  # the window start floored to that width, as the card's SRQL rollup query does,
  # so the bucket holding the window start counts toward coverage instead of
  # reading as a gap of up to one bucket.
  @logs_rollup_window_clause "bucket >= time_bucket(INTERVAL '5 minutes', now() - INTERVAL '24 hours')"

  defp logs_rollup_latest_bucket do
    case SQL.query(
           CoreRepo,
           "SELECT max(bucket) FROM logs_severity_stats_5m WHERE #{@logs_rollup_window_clause}",
           []
         ) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  defp logs_rollup_window_start_bucket do
    case SQL.query(
           CoreRepo,
           """
           SELECT bucket
           FROM logs_severity_stats_5m
           WHERE #{@logs_rollup_window_clause}
           ORDER BY bucket ASC
           LIMIT 1
           """,
           []
         ) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  defp traces_rollup_exists? do
    case SQL.query(
           CoreRepo,
           """
           SELECT EXISTS(
             SELECT 1
             FROM timescaledb_information.continuous_aggregates
             WHERE view_schema = 'platform' AND view_name = 'traces_stats_5m'
           )
           """,
           []
         ) do
      {:ok, %{rows: [[value]]}} -> value == true
      _ -> false
    end
  end

  defp raw_traces_latest_timestamp do
    case SQL.query(CoreRepo, "SELECT max(timestamp) FROM otel_traces", []) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  defp trace_summaries_latest_timestamp do
    case SQL.query(CoreRepo, "SELECT max(timestamp) FROM otel_trace_summaries", []) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  defp traces_rollup_latest_bucket do
    case SQL.query(CoreRepo, "SELECT max(bucket) FROM traces_stats_5m", []) do
      {:ok, %{rows: [[value]]}} -> normalize_datetime(value)
      _ -> nil
    end
  end

  defp normalize_datetime(%DateTime{} = value), do: value
  defp normalize_datetime(%NaiveDateTime{} = value), do: DateTime.from_naive!(value, "Etc/UTC")
  defp normalize_datetime(_), do: nil

  defp lag_seconds(%DateTime{} = newer, %DateTime{} = older) do
    max(DateTime.diff(newer, older, :second), 0)
  end

  defp lag_seconds(_, _), do: nil

  defp trace_rollup_stale_threshold_seconds do
    Application.get_env(:serviceradar_web_ng, :trace_rollup_stale_threshold_seconds, 30 * 60)
  end

  defp logs_rollup_stale_threshold_seconds do
    Application.get_env(:serviceradar_web_ng, :logs_rollup_stale_threshold_seconds, 15 * 60)
  end

  defp stale?(lag_seconds, threshold_seconds) when is_integer(lag_seconds) and is_integer(threshold_seconds) do
    lag_seconds > threshold_seconds
  end

  defp stale?(_, _), do: false

  defp maybe_add_message(messages, true, message) when is_binary(message), do: messages ++ [message]

  defp maybe_add_message(messages, _, _), do: messages

  defp format_lag(seconds) when is_integer(seconds) and seconds >= 3600 do
    hours = div(seconds, 3600)
    minutes = div(rem(seconds, 3600), 60)
    "#{hours}h #{minutes}m"
  end

  defp format_lag(seconds) when is_integer(seconds) and seconds >= 60 do
    minutes = div(seconds, 60)
    rem_seconds = rem(seconds, 60)
    "#{minutes}m #{rem_seconds}s"
  end

  defp format_lag(seconds) when is_integer(seconds), do: "#{seconds}s"
  defp format_lag(_), do: "unknown"

  defp to_int(value) when is_integer(value), do: value
  defp to_int(value) when is_float(value), do: trunc(value)
  defp to_int(%Decimal{} = value), do: Decimal.to_integer(value)

  defp to_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      {parsed, _} -> parsed
      :error -> 0
    end
  end

  defp to_int(_), do: 0
end
