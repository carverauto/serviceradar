defmodule ServiceRadar.Accounting.PercentileCalculator do
  @moduledoc """
  Deterministic exact discrete nearest-rank 95th-percentile billing engine.

  Enforces one canonical 4-step convention reproduced identically across CNPG
  and StarRocks:

    1. Derive per-second rates from cumulative SNMP octet counters using
       elapsed time, counter width (32-bit/64-bit), wrap detection, and reset
       suppression, then align to 5-minute UTC buckets (`floor(unix_s / 300) * 300`)
       and compute each member port's independent mean `in_bps` and `out_bps`.
    2. Sum per-port mean rates across member ports for each bucket. Exclude
       buckets where zero member ports reported from `N`, and treat missing
       members in partially observed buckets as `0 bps` while counting them in
       `incomplete_bucket_count`.
    3. Apply directional selection per bucket according to `calculation_method`:
       `max_in_out_5m`, `combined_5m`, `in_only_5m`, or `out_only_5m`.
    4. Select the exact discrete nearest-rank value at 1-based sorted index
       `ceil(0.95 * N)`. Continuous (`percentile_cont`) and approximate
       (`percentile_approx`) percentiles are forbidden.
  """

  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.MetricConsumers

  @bucket_seconds 300
  @lookback_seconds 900
  @counter_modulus_32 4_294_967_296
  @counter_modulus_64 18_446_744_073_709_551_616
  @valid_methods ~w(max_in_out_5m combined_5m in_only_5m out_only_5m)
  @in_octet_metrics ~w(ifHCInOctets ifInOctets)
  @out_octet_metrics ~w(ifHCOutOctets ifOutOctets)
  @all_octet_metrics @in_octet_metrics ++ @out_octet_metrics

  @type calculation_method :: String.t()

  @type sample :: %{
          required(:timestamp) => DateTime.t() | integer(),
          required(:port_key) => String.t(),
          optional(:in_bps) => number() | nil,
          optional(:out_bps) => number() | nil,
          optional(:in_octets_delta) => number() | nil,
          optional(:out_octets_delta) => number() | nil,
          optional(:in_octets) => number() | nil,
          optional(:out_octets) => number() | nil,
          optional(:counter_width) => pos_integer() | nil,
          optional(:scale) => number() | nil,
          optional(:max_rate_per_second) => number() | nil,
          optional(:elapsed_seconds) => number() | nil
        }

  @type bucket_point :: %{
          bucket_start: integer(),
          timestamp: String.t(),
          in_bps: non_neg_integer(),
          out_bps: non_neg_integer(),
          selected_bps: non_neg_integer(),
          observed_members: pos_integer(),
          incomplete?: boolean()
        }

  @type result :: %{
          calculation_method: calculation_method(),
          commitment_bps: non_neg_integer(),
          p95_in_bps: non_neg_integer(),
          p95_out_bps: non_neg_integer(),
          p95_billable_bps: non_neg_integer(),
          avg_in_bps: non_neg_integer(),
          avg_out_bps: non_neg_integer(),
          max_in_bps: non_neg_integer(),
          max_out_bps: non_neg_integer(),
          total_in_bytes: non_neg_integer(),
          total_out_bytes: non_neg_integer(),
          overage_bps: non_neg_integer(),
          headroom_bps: non_neg_integer(),
          observed_bucket_count: non_neg_integer(),
          expected_bucket_count: non_neg_integer(),
          incomplete_bucket_count: non_neg_integer(),
          series: [bucket_point()]
        }

  @doc "Bucket width in seconds (5-minute aligned UTC buckets)."
  @spec bucket_seconds() :: pos_integer()
  def bucket_seconds, do: @bucket_seconds

  @doc "Lookback padding in seconds so the first in-window counter has a predecessor."
  @spec lookback_seconds() :: pos_integer()
  def lookback_seconds, do: @lookback_seconds

  @doc "Supported canonical 95th-percentile calculation methods."
  @spec valid_methods() :: [String.t()]
  def valid_methods, do: @valid_methods

  @doc "Returns true when `method` is a canonical calculation method."
  @spec valid_method?(term()) :: boolean()
  def valid_method?(method), do: method in @valid_methods

  @doc "Normalizes an indexed SNMP metric name such as `ifHCInOctets::ifindex:7` to `ifHCInOctets`."
  @spec normalize_metric_name(String.t() | term()) :: String.t()
  def normalize_metric_name(name) when is_binary(name) do
    name |> String.split("::", parts: 2) |> List.first()
  end

  def normalize_metric_name(other), do: to_string(other)

  @doc """
  Exact discrete nearest-rank 95th percentile at 1-based index `ceil(0.95 * N)`.
  Returns `0` for an empty list.
  """
  @spec exact_p95([number()]) :: non_neg_integer()
  def exact_p95([]), do: 0

  def exact_p95(values) when is_list(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    rank = div(95 * n + 99, 100)
    index = max(0, min(n - 1, rank - 1))

    sorted
    |> Enum.at(index)
    |> round_non_neg()
  end

  @doc """
  Derives per-second rate from two consecutive cumulative counter observations
  using elapsed time, counter width, wrap plausibility, and reset suppression.
  Returns `nil` on counter reset, reset anchor discontinuity, or invalid elapsed duration.
  """
  @spec counter_rate(number(), number(), number(), keyword()) :: float() | nil
  def counter_rate(current, previous, elapsed_seconds, opts \\ [])
      when is_number(current) and is_number(previous) and is_number(elapsed_seconds) do
    prev_anchor = Keyword.get(opts, :previous_reset_anchor)
    cur_anchor = Keyword.get(opts, :reset_anchor)

    if elapsed_seconds <= 0 or current < 0 or previous < 0 or
         reset_anchor_changed?(prev_anchor, cur_anchor) do
      nil
    else
      width = Keyword.get(opts, :counter_width)
      max_rate = Keyword.get(opts, :max_rate_per_second)
      scale = Keyword.get(opts, :scale) || 1.0
      rate = derive_unscaled_rate(current, previous, elapsed_seconds * 1.0, width, max_rate)
      if is_number(rate), do: rate * scale
    end
  end

  defp reset_anchor_changed?(prev_anchor, cur_anchor) do
    cur = normalize_anchor(cur_anchor)
    prev = normalize_anchor(prev_anchor)

    cond do
      is_nil(cur) -> false
      String.downcase(cur) in ["reconnect", "gap", "reset", "true", "1"] -> true
      not is_nil(prev) and cur != prev -> true
      true -> false
    end
  end

  defp normalize_anchor(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_anchor(_), do: nil

  defp derive_unscaled_rate(cur, prev, elapsed, width, max_rate) do
    cond do
      cur >= prev ->
        rate = (cur - prev) / elapsed
        if is_nil(max_rate) or rate <= max_rate, do: rate

      width == 64 and is_number(max_rate) ->
        wrapped = (@counter_modulus_64 - prev + cur) / elapsed
        if wrapped <= max_rate, do: wrapped

      width == 32 ->
        wrapped = (@counter_modulus_32 - prev + cur) / elapsed
        ceiling = if is_number(max_rate), do: max_rate, else: @counter_modulus_32 * 1.0
        if wrapped <= ceiling, do: wrapped

      is_nil(width) and prev < @counter_modulus_32 ->
        wrapped = (@counter_modulus_32 - prev + cur) / elapsed
        ceiling = if is_number(max_rate), do: max_rate, else: @counter_modulus_32 * 1.0
        if wrapped <= ceiling, do: wrapped

      true ->
        nil
    end
  end

  @doc """
  Computes exact 95th-percentile billing totals over port samples.

  Supports pre-computed rates (`:in_bps`/`:out_bps`), delta octets
  (`:in_octets_delta`/`:out_octets_delta`), and cumulative counters
  (`:in_octets`/`:out_octets` with elapsed time and wrap/reset handling).
  Inbound and outbound samples are averaged independently so opposite-direction
  rows never inject artificial zeros.
  """
  @spec compute([sample()], keyword()) ::
          {:ok, result()} | {:error, {:invalid_method, term()} | {:invalid_timestamp, term()}}
  def compute(samples, opts \\ []) when is_list(samples) do
    method = Keyword.get(opts, :calculation_method, "max_in_out_5m")

    if valid_method?(method) do
      commitment_bps = opts |> Keyword.get(:commitment_bps, 0) |> round_non_neg()
      member_ports = opts |> Keyword.get(:member_ports, []) |> MapSet.new()
      member_filter? = MapSet.size(member_ports) > 0
      expected_members = if member_filter?, do: MapSet.size(member_ports), else: 0
      window_start = Keyword.get(opts, :window_start)
      window_end = Keyword.get(opts, :window_end)

      with {:ok, normalized} <- normalize_and_rate_samples(samples, window_start, window_end) do
        port_buckets = build_port_buckets(normalized, member_ports, member_filter?)

        float_buckets =
          port_buckets
          |> Enum.group_by(fn {{bucket_ts, _port_key}, _rates} -> bucket_ts end)
          |> Enum.sort_by(fn {bucket_ts, _entries} -> bucket_ts end)
          |> Enum.map(fn {bucket_ts, entries} ->
            in_bps_f =
              entries
              |> Enum.map(fn {_k, {port_in, _port_out}} -> port_in end)
              |> Enum.sum()

            out_bps_f =
              entries
              |> Enum.map(fn {_k, {_port_in, port_out}} -> port_out end)
              |> Enum.sum()

            observed_members = length(entries)
            incomplete? = expected_members > 0 and observed_members < expected_members
            selected_f = select_direction(in_bps_f, out_bps_f, method)

            %{
              bucket_start: bucket_ts,
              timestamp: bucket_ts |> DateTime.from_unix!() |> DateTime.to_iso8601(),
              in_bps_f: in_bps_f,
              out_bps_f: out_bps_f,
              selected_bps_f: selected_f,
              in_bps: round_non_neg(in_bps_f),
              out_bps: round_non_neg(out_bps_f),
              selected_bps: round_non_neg(selected_f),
              observed_members: observed_members,
              incomplete?: incomplete?
            }
          end)

        observed_count = length(float_buckets)

        expected_count =
          case Keyword.get(opts, :expected_bucket_count) do
            n when is_integer(n) and n >= observed_count -> n
            _ -> observed_count
          end

        incomplete_count = Enum.count(float_buckets, & &1.incomplete?)

        in_floats = Enum.map(float_buckets, & &1.in_bps_f)
        out_floats = Enum.map(float_buckets, & &1.out_bps_f)
        selected_floats = Enum.map(float_buckets, & &1.selected_bps_f)

        p95_in = exact_p95(in_floats)
        p95_out = exact_p95(out_floats)
        p95_billable = exact_p95(selected_floats)

        avg_in = average_non_neg(in_floats)
        avg_out = average_non_neg(out_floats)
        max_in = if in_floats == [], do: 0, else: round_non_neg(Enum.max(in_floats))
        max_out = if out_floats == [], do: 0, else: round_non_neg(Enum.max(out_floats))

        total_in_bytes =
          float_buckets
          |> Enum.reduce(0.0, fn b, acc ->
            overlap_s = bucket_overlap_seconds(b.bucket_start, window_start, window_end)
            acc + b.in_bps_f * overlap_s / 8.0
          end)
          |> round_non_neg()

        total_out_bytes =
          float_buckets
          |> Enum.reduce(0.0, fn b, acc ->
            overlap_s = bucket_overlap_seconds(b.bucket_start, window_start, window_end)
            acc + b.out_bps_f * overlap_s / 8.0
          end)
          |> round_non_neg()

        overage_bps = max(0, p95_billable - commitment_bps)
        headroom_bps = max(0, commitment_bps - p95_billable)

        series =
          Enum.map(float_buckets, fn b ->
            Map.drop(b, [:in_bps_f, :out_bps_f, :selected_bps_f])
          end)

        {:ok,
         %{
           calculation_method: method,
           commitment_bps: commitment_bps,
           p95_in_bps: p95_in,
           p95_out_bps: p95_out,
           p95_billable_bps: p95_billable,
           avg_in_bps: avg_in,
           avg_out_bps: avg_out,
           max_in_bps: max_in,
           max_out_bps: max_out,
           total_in_bytes: total_in_bytes,
           total_out_bytes: total_out_bytes,
           overage_bps: overage_bps,
           headroom_bps: headroom_bps,
           observed_bucket_count: observed_count,
           expected_bucket_count: expected_count,
           incomplete_bucket_count: incomplete_count,
           series: series
         }}
      end
    else
      {:error, {:invalid_method, method}}
    end
  end

  @doc """
  Computes per-link (including per-link time series for stacked charts) and
  combined `Now`, `Avg`, `Max`, `95th`, and `Total` summary metrics for a
  backbone capacity group.
  """
  @spec aggregate_backbone([sample()], keyword()) :: map()
  def aggregate_backbone(samples, opts \\ []) when is_list(samples) do
    method = Keyword.get(opts, :calculation_method, "max_in_out_5m")
    member_ports = opts |> Keyword.get(:member_ports, []) |> Enum.uniq()
    window_start = Keyword.get(opts, :window_start)
    window_end = Keyword.get(opts, :window_end)

    compute_opts = [
      calculation_method: method,
      window_start: window_start,
      window_end: window_end
    ]

    {:ok, combined} = compute(samples, Keyword.put(compute_opts, :member_ports, member_ports))
    last_combined = List.last(combined.series)
    latest_bucket_ts = last_combined && last_combined.bucket_start

    by_port =
      samples
      |> Enum.group_by(& &1.port_key)
      |> Map.new(fn {port_key, port_samples} ->
        {:ok, stats} = compute(port_samples, Keyword.put(compute_opts, :member_ports, [port_key]))

        latest_entry =
          if latest_bucket_ts do
            Enum.find(stats.series, &(&1.bucket_start == latest_bucket_ts))
          end

        {port_key,
         %{
           port_key: port_key,
           now_in_bps: if(latest_entry, do: latest_entry.in_bps, else: 0),
           now_out_bps: if(latest_entry, do: latest_entry.out_bps, else: 0),
           avg_in_bps: stats.avg_in_bps,
           avg_out_bps: stats.avg_out_bps,
           max_in_bps: stats.max_in_bps,
           max_out_bps: stats.max_out_bps,
           p95_in_bps: stats.p95_in_bps,
           p95_out_bps: stats.p95_out_bps,
           p95_billable_bps: stats.p95_billable_bps,
           total_in_bytes: stats.total_in_bytes,
           total_out_bytes: stats.total_out_bytes,
           series: stats.series
         }}
      end)

    %{
      calculation_method: method,
      series: combined.series,
      links:
        Enum.map(
          if(member_ports == [], do: Map.keys(by_port), else: member_ports),
          fn key ->
            Map.get(by_port, key, empty_link_summary(key))
          end
        ),
      combined: %{
        now_in_bps: if(last_combined, do: last_combined.in_bps, else: 0),
        now_out_bps: if(last_combined, do: last_combined.out_bps, else: 0),
        avg_in_bps: combined.avg_in_bps,
        avg_out_bps: combined.avg_out_bps,
        max_in_bps: combined.max_in_bps,
        max_out_bps: combined.max_out_bps,
        p95_in_bps: combined.p95_in_bps,
        p95_out_bps: combined.p95_out_bps,
        p95_billable_bps: combined.p95_billable_bps,
        total_in_bytes: combined.total_in_bytes,
        total_out_bytes: combined.total_out_bytes,
        observed_bucket_count: combined.observed_bucket_count,
        expected_bucket_count: combined.expected_bucket_count,
        incomplete_bucket_count: combined.incomplete_bucket_count
      }
    }
  end

  @doc """
  Computes 3-phase current/power imbalance percentage:
  `max(|phase - mean|) / mean * 100`.
  Returns `0.0` when fewer than 2 positive phase values are supplied.
  """
  @spec phase_imbalance_pct([number()]) :: float()
  def phase_imbalance_pct(phase_values) when is_list(phase_values) do
    values =
      phase_values
      |> Enum.filter(&is_number/1)
      |> Enum.map(&(&1 * 1.0))

    if length(values) < 2 do
      0.0
    else
      mean = Enum.sum(values) / length(values)

      if mean <= 0.0 do
        0.0
      else
        max_dev = values |> Enum.map(&abs(&1 - mean)) |> Enum.max()
        Float.round(max_dev / mean * 100.0, 3)
      end
    end
  end

  @doc """
  Generates the canonical CNPG SQL statement computing exact discrete
  nearest-rank 95th percentile (`percentile_disc(0.95)`) directly against
  `platform.timeseries_metrics` joined with `platform.billing_port_members`.

  Parameters:
    * `$1` - lookback start (`period_start - 15 minutes`)
    * `$2` - `period_start`
    * `$3` - `period_end`
    * `$4` - `billing_account_id` (UUID)
  """
  @spec cnpg_percentile_sql(calculation_method(), keyword()) :: String.t()
  def cnpg_percentile_sql(method \\ "max_in_out_5m", opts \\ []) when method in @valid_methods do
    dir_expr = direction_expr(method)
    cte = cnpg_base_cte(opts)

    """
    #{cte},
    selected AS (
      SELECT
        bucket_ts,
        bucket_in_bps,
        bucket_out_bps,
        #{dir_expr} AS selected_bps,
        observed_members,
        expected_members
      FROM summed
    )
    SELECT
      ROUND(COALESCE(percentile_disc(0.95) WITHIN GROUP (ORDER BY bucket_in_bps), 0))::bigint AS p95_in_bps,
      ROUND(COALESCE(percentile_disc(0.95) WITHIN GROUP (ORDER BY bucket_out_bps), 0))::bigint AS p95_out_bps,
      ROUND(COALESCE(percentile_disc(0.95) WITHIN GROUP (ORDER BY selected_bps), 0))::bigint AS p95_billable_bps,
      ROUND(COALESCE(AVG(bucket_in_bps), 0))::bigint AS avg_in_bps,
      ROUND(COALESCE(AVG(bucket_out_bps), 0))::bigint AS avg_out_bps,
      ROUND(COALESCE(MAX(bucket_in_bps), 0))::bigint AS max_in_bps,
      ROUND(COALESCE(MAX(bucket_out_bps), 0))::bigint AS max_out_bps,
      COUNT(*)::int AS observed_bucket_count,
      COUNT(*) FILTER (WHERE expected_members > 0 AND observed_members < expected_members)::int AS incomplete_bucket_count,
      ROUND(COALESCE(SUM(bucket_in_bps * 300.0 / 8.0), 0))::bigint AS total_in_bytes,
      ROUND(COALESCE(SUM(bucket_out_bps * 300.0 / 8.0), 0))::bigint AS total_out_bytes
    FROM selected
    """
  end

  @doc """
  Generates the companion CNPG SQL returning per-bucket per-port mean rates
  using the exact same counter-rate CTE as `cnpg_percentile_sql/2`.
  """
  @spec cnpg_port_bucket_series_sql(keyword()) :: String.t()
  def cnpg_port_bucket_series_sql(opts \\ []) do
    cte = cnpg_base_cte(opts)

    """
    #{cte}
    SELECT
      bucket_ts,
      port_key,
      port_in_bps,
      port_out_bps
    FROM port_buckets
    ORDER BY bucket_ts ASC, port_key ASC
    """
  end

  @doc """
  Generates the canonical StarRocks SQL statement computing exact discrete
  nearest-rank 95th percentile using `ROW_NUMBER()` at `CEIL(0.95 * bucket_n)`
  directly against `serviceradar.timeseries_metrics` restricted to `member_ports`.

  `opts`:
    * `:table` - StarRocks table name (default `StarRocksEnv.table("timeseries_metrics")`)
    * `:member_ports` - list of `%{device_uid: _, interface_uid: _, if_index: _}` maps
    * `:lookback_start` - ISO UTC string or `DateTime.t()`
    * `:period_start` - ISO UTC string or `DateTime.t()`
    * `:period_end` - ISO UTC string or `DateTime.t()`
  """
  @spec starrocks_percentile_sql(calculation_method(), keyword()) :: String.t()
  def starrocks_percentile_sql(method \\ "max_in_out_5m", opts \\ [])
      when method in @valid_methods do
    dir_expr = direction_expr(method)
    member_ports = Keyword.get(opts, :member_ports, [])
    expected_members = length(member_ports)
    cte = starrocks_base_cte(opts)

    """
    #{cte},
    selected AS (
      SELECT
        bucket_ts,
        bucket_in_bps,
        bucket_out_bps,
        #{dir_expr} AS selected_bps,
        observed_members,
        ROW_NUMBER() OVER (ORDER BY bucket_in_bps ASC) AS rn_in,
        ROW_NUMBER() OVER (ORDER BY bucket_out_bps ASC) AS rn_out,
        ROW_NUMBER() OVER (ORDER BY #{dir_expr} ASC) AS rn_sel,
        COUNT(*) OVER () AS bucket_n
      FROM summed
    )
    SELECT
      ROUND(COALESCE(MAX(CASE WHEN rn_in = CAST(CEIL(0.95 * bucket_n) AS BIGINT) THEN bucket_in_bps END), 0)) AS p95_in_bps,
      ROUND(COALESCE(MAX(CASE WHEN rn_out = CAST(CEIL(0.95 * bucket_n) AS BIGINT) THEN bucket_out_bps END), 0)) AS p95_out_bps,
      ROUND(COALESCE(MAX(CASE WHEN rn_sel = CAST(CEIL(0.95 * bucket_n) AS BIGINT) THEN selected_bps END), 0)) AS p95_billable_bps,
      ROUND(COALESCE(AVG(bucket_in_bps), 0)) AS avg_in_bps,
      ROUND(COALESCE(AVG(bucket_out_bps), 0)) AS avg_out_bps,
      ROUND(COALESCE(MAX(bucket_in_bps), 0)) AS max_in_bps,
      ROUND(COALESCE(MAX(bucket_out_bps), 0)) AS max_out_bps,
      COALESCE(MAX(bucket_n), 0) AS observed_bucket_count,
      COALESCE(SUM(CASE WHEN #{expected_members} > 0 AND observed_members < #{expected_members} THEN 1 ELSE 0 END), 0) AS incomplete_bucket_count,
      ROUND(COALESCE(SUM(bucket_in_bps * 300.0 / 8.0), 0)) AS total_in_bytes,
      ROUND(COALESCE(SUM(bucket_out_bps * 300.0 / 8.0), 0)) AS total_out_bytes
    FROM selected
    """
  end

  @doc """
  Generates the companion StarRocks SQL returning per-bucket per-port mean rates
  using the exact same counter-rate CTE as `starrocks_percentile_sql/2`.
  """
  @spec starrocks_port_bucket_series_sql(keyword()) :: String.t()
  def starrocks_port_bucket_series_sql(opts \\ []) do
    cte = starrocks_base_cte(opts)

    """
    #{cte}
    SELECT
      bucket_ts,
      port_key,
      port_in_bps,
      port_out_bps
    FROM port_buckets
    ORDER BY bucket_ts ASC, port_key ASC
    """
  end

  defp cnpg_base_cte(opts) do
    member_source =
      case Keyword.get(opts, :member_ports) do
        ports when is_list(ports) and ports != [] ->
          values =
            Enum.map_join(ports, ", ", fn p ->
              dev = escape_sql(Map.get(p, :device_uid, Map.get(p, "device_uid", "")))
              iface = escape_sql(Map.get(p, :interface_uid, Map.get(p, "interface_uid", "")))
              if_idx = Map.get(p, :if_index, Map.get(p, "if_index"))
              idx_sql = if is_integer(if_idx), do: "#{if_idx}::int", else: "NULL::int"
              "('#{dev}'::text, '#{iface}'::text, #{idx_sql})"
            end)

          """
          active_members_raw AS (
            SELECT device_uid, interface_uid, if_index,
              device_uid || ':' || interface_uid AS port_key
            FROM (VALUES #{values}) AS m(device_uid, interface_uid, if_index)
          )
          """

        _ ->
          """
          active_members_raw AS (
            SELECT device_uid, interface_uid, if_index,
              device_uid || ':' || interface_uid AS port_key
            FROM platform.billing_port_members
            WHERE billing_account_id = $4 AND active = true
          )
          """
      end

    elapsed =
      "FLOOR(EXTRACT(EPOCH FROM (timestamp - previous_timestamp)) * 1000)::double precision / 1000.0"

    rate_expr = MetricConsumers.counter_rate_sql(elapsed)
    in_list = Enum.map_join(@in_octet_metrics, ", ", &"'#{&1}'")
    out_list = Enum.map_join(@out_octet_metrics, ", ", &"'#{&1}'")
    all_list = Enum.map_join(@all_octet_metrics, ", ", &"'#{&1}'")

    """
    WITH #{member_source},
    active_members AS (
      SELECT
        device_uid,
        interface_uid,
        if_index,
        port_key,
        CASE
          WHEN if_index IS NOT NULL
            AND ROW_NUMBER() OVER (PARTITION BY device_uid, if_index ORDER BY interface_uid ASC) = 1
          THEN if_index
          ELSE NULL
        END AS fallback_if_index
      FROM active_members_raw
    ),
    member_count AS (
      SELECT COUNT(*)::int AS expected_members FROM active_members
    ),
    matched_raw AS (
      SELECT
        tm.timestamp,
        tm.gateway_id,
        COALESCE(tm.agent_id, '') AS agent_id,
        tm.series_key,
        tm.device_id,
        tm.metric_name,
        split_part(tm.metric_name, '::', 1) AS base_metric,
        tm.value,
        COALESCE(tm.scale, 1.0) AS scale,
        COALESCE(tm.is_delta, false) AS is_delta,
        tm.counter_width,
        NULLIF(tm.metadata->>'reset_anchor', '') AS reset_anchor,
        CASE
          WHEN (tm.metadata->>'max_counter_rate_per_second') ~ '^[0-9]+(\\.[0-9]+)?$'
            THEN (tm.metadata->>'max_counter_rate_per_second')::double precision
          ELSE NULL
        END AS max_rate_per_second,
        am.port_key
      FROM platform.timeseries_metrics tm
      JOIN active_members am
        ON tm.device_id = am.device_uid
        AND (
          NULLIF(TRIM(tm.tags->>'interface_uid'), '') = am.interface_uid
          OR (
            NULLIF(TRIM(tm.tags->>'interface_uid'), '') IS NULL
            AND am.fallback_if_index IS NOT NULL
            AND tm.if_index = am.fallback_if_index
          )
        )
      WHERE tm.metric_type = 'snmp'
        AND split_part(tm.metric_name, '::', 1) IN (#{all_list})
        AND tm.timestamp >= $1
        AND tm.timestamp < $3
    ),
    ordered AS (
      SELECT
        *,
        LAG(value) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY timestamp ASC
        ) AS previous_value,
        LAG(timestamp) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY timestamp ASC
        ) AS previous_timestamp,
        SUM(CASE WHEN reset_anchor IS NOT NULL THEN 1 ELSE 0 END) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY timestamp ASC
          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS anchor_grp
      FROM matched_raw
    ),
    anchored AS (
      SELECT
        *,
        MAX(reset_anchor) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name, anchor_grp
        ) AS known_reset_anchor
      FROM ordered
    ),
    with_prev_anchor AS (
      SELECT
        *,
        LAG(known_reset_anchor) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY timestamp ASC
        ) AS previous_reset_anchor
      FROM anchored
    ),
    rated AS (
      SELECT
        to_timestamp(floor(extract(epoch FROM timestamp) / 300) * 300) AT TIME ZONE 'UTC' AS bucket_ts,
        port_key,
        base_metric,
        CASE
          WHEN is_delta THEN
            CASE
              WHEN value >= 0 THEN (value * scale) / COALESCE(NULLIF(#{elapsed}, 0), 300.0) * 8.0
              ELSE NULL
            END
          WHEN reset_anchor IS NOT NULL AND (
            LOWER(reset_anchor) IN ('reconnect', 'gap', 'reset', 'true', '1')
            OR (previous_reset_anchor IS NOT NULL AND reset_anchor <> previous_reset_anchor)
          ) THEN NULL
          WHEN previous_value IS NOT NULL AND timestamp > previous_timestamp AND value >= 0 AND previous_value >= 0 THEN
            (#{rate_expr}) * scale * 8.0
          ELSE NULL
        END AS rate_bps
      FROM with_prev_anchor
      WHERE timestamp >= $2 AND timestamp < $3
    ),
    port_buckets AS (
      SELECT
        bucket_ts,
        port_key,
        COALESCE(AVG(CASE WHEN base_metric IN (#{in_list}) THEN rate_bps END), 0.0) AS port_in_bps,
        COALESCE(AVG(CASE WHEN base_metric IN (#{out_list}) THEN rate_bps END), 0.0) AS port_out_bps
      FROM rated
      WHERE rate_bps IS NOT NULL
      GROUP BY bucket_ts, port_key
    ),
    summed AS (
      SELECT
        pb.bucket_ts,
        SUM(pb.port_in_bps) AS bucket_in_bps,
        SUM(pb.port_out_bps) AS bucket_out_bps,
        COUNT(*)::int AS observed_members,
        mc.expected_members
      FROM port_buckets pb
      CROSS JOIN member_count mc
      GROUP BY pb.bucket_ts, mc.expected_members
    )
    """
  end

  defp starrocks_base_cte(opts) do
    table = Keyword.get(opts, :table, StarRocksEnv.table("timeseries_metrics"))
    member_ports = Keyword.get(opts, :member_ports, [])
    lookback = format_sr_bound(Keyword.get(opts, :lookback_start), "?")
    p_start = format_sr_bound(Keyword.get(opts, :period_start), "?")
    p_end = format_sr_bound(Keyword.get(opts, :period_end), "?")

    {member_where, port_key_case} = starrocks_member_clauses(member_ports)
    elapsed = "TIMESTAMPDIFF(MILLISECOND, previous_timestamp, `timestamp`) / 1000.0"
    rate_expr = MetricConsumers.counter_rate_sql(elapsed)
    in_list = Enum.map_join(@in_octet_metrics, ", ", &"'#{&1}'")
    out_list = Enum.map_join(@out_octet_metrics, ", ", &"'#{&1}'")
    all_list = Enum.map_join(@all_octet_metrics, ", ", &"'#{&1}'")

    """
    WITH matched_raw AS (
      SELECT
        `timestamp`,
        gateway_id,
        COALESCE(agent_id, '') AS agent_id,
        series_key,
        device_id,
        metric_name,
        split_part(metric_name, '::', 1) AS base_metric,
        value,
        COALESCE(scale, 1.0) AS scale,
        COALESCE(is_delta, false) AS is_delta,
        counter_width,
        NULLIF(get_json_string(metadata, '$.reset_anchor'), '') AS reset_anchor,
        CAST(get_json_string(metadata, '$.max_counter_rate_per_second') AS DOUBLE) AS max_rate_per_second,
        #{port_key_case} AS port_key
      FROM #{table}
      WHERE metric_type = 'snmp'
        AND split_part(metric_name, '::', 1) IN (#{all_list})
        AND (#{member_where})
        AND `timestamp` >= #{lookback}
        AND `timestamp` < #{p_end}
    ),
    ordered AS (
      SELECT
        *,
        LAG(value) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY `timestamp` ASC
        ) AS previous_value,
        LAG(`timestamp`) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY `timestamp` ASC
        ) AS previous_timestamp,
        SUM(CASE WHEN reset_anchor IS NOT NULL THEN 1 ELSE 0 END) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY `timestamp` ASC
          ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
        ) AS anchor_grp
      FROM matched_raw
      WHERE port_key IS NOT NULL
    ),
    anchored AS (
      SELECT
        *,
        MAX(reset_anchor) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name, anchor_grp
        ) AS known_reset_anchor
      FROM ordered
    ),
    with_prev_anchor AS (
      SELECT
        *,
        LAG(known_reset_anchor) OVER (
          PARTITION BY gateway_id, agent_id, series_key, device_id, metric_name
          ORDER BY `timestamp` ASC
        ) AS previous_reset_anchor
      FROM anchored
    ),
    rated AS (
      SELECT
        FROM_UNIXTIME(FLOOR(UNIX_TIMESTAMP(`timestamp`) / 300) * 300) AS bucket_ts,
        port_key,
        base_metric,
        CASE
          WHEN is_delta THEN
            CASE
              WHEN value >= 0 THEN (value * scale) / COALESCE(NULLIF(#{elapsed}, 0), 300.0) * 8.0
              ELSE NULL
            END
          WHEN reset_anchor IS NOT NULL AND (
            LOWER(reset_anchor) IN ('reconnect', 'gap', 'reset', 'true', '1')
            OR (previous_reset_anchor IS NOT NULL AND reset_anchor <> previous_reset_anchor)
          ) THEN NULL
          WHEN previous_value IS NOT NULL AND `timestamp` > previous_timestamp AND value >= 0 AND previous_value >= 0 THEN
            (#{rate_expr}) * scale * 8.0
          ELSE NULL
        END AS rate_bps
      FROM with_prev_anchor
      WHERE `timestamp` >= #{p_start} AND `timestamp` < #{p_end}
    ),
    port_buckets AS (
      SELECT
        bucket_ts,
        port_key,
        COALESCE(AVG(CASE WHEN base_metric IN (#{in_list}) THEN rate_bps END), 0.0) AS port_in_bps,
        COALESCE(AVG(CASE WHEN base_metric IN (#{out_list}) THEN rate_bps END), 0.0) AS port_out_bps
      FROM rated
      WHERE rate_bps IS NOT NULL
      GROUP BY bucket_ts, port_key
    ),
    summed AS (
      SELECT
        bucket_ts,
        SUM(port_in_bps) AS bucket_in_bps,
        SUM(port_out_bps) AS bucket_out_bps,
        COUNT(*) AS observed_members
      FROM port_buckets
      GROUP BY bucket_ts
    )
    """
  end

  defp starrocks_member_clauses([]), do: {"1 = 0", "CAST(NULL AS VARCHAR)"}

  defp starrocks_member_clauses(ports) do
    sorted_ports =
      Enum.sort_by(ports, fn p ->
        {
          to_string(Map.get(p, :device_uid, Map.get(p, "device_uid", ""))),
          to_string(Map.get(p, :interface_uid, Map.get(p, "interface_uid", "")))
        }
      end)

    src_iface = "NULLIF(TRIM(get_json_string(tags, '$.interface_uid')), '')"

    conditions =
      Enum.map(sorted_ports, fn p ->
        dev = escape_sql(Map.get(p, :device_uid, Map.get(p, "device_uid", "")))
        iface = escape_sql(Map.get(p, :interface_uid, Map.get(p, "interface_uid", "")))
        if_idx = Map.get(p, :if_index, Map.get(p, "if_index"))

        iface_cond =
          if is_integer(if_idx) do
            "(#{src_iface} = '#{iface}' OR (#{src_iface} IS NULL AND if_index = #{if_idx}))"
          else
            "#{src_iface} = '#{iface}'"
          end

        cond_sql = "(device_id = '#{dev}' AND #{iface_cond})"
        {cond_sql, "'#{dev}:#{iface}'"}
      end)

    where_sql = Enum.map_join(conditions, " OR ", fn {c, _k} -> c end)

    case_sql =
      "CASE " <>
        Enum.map_join(conditions, " ", fn {c, k} -> "WHEN #{c} THEN #{k}" end) <>
        " ELSE NULL END"

    {where_sql, case_sql}
  end

  defp format_sr_bound(%DateTime{} = dt, _fallback),
    do: "'#{Calendar.strftime(dt, "%Y-%m-%d %H:%M:%S")}'"

  defp format_sr_bound(bin, _fallback) when is_binary(bin), do: "'#{escape_sql(bin)}'"
  defp format_sr_bound(nil, fallback), do: fallback

  defp direction_expr("max_in_out_5m"), do: "GREATEST(bucket_in_bps, bucket_out_bps)"
  defp direction_expr("combined_5m"), do: "(bucket_in_bps + bucket_out_bps)"
  defp direction_expr("in_only_5m"), do: "bucket_in_bps"
  defp direction_expr("out_only_5m"), do: "bucket_out_bps"

  defp normalize_and_rate_samples(samples, window_start, window_end) do
    with {:ok, parsed} <- parse_sample_timestamps(samples) do
      {counter_samples, direct_samples} =
        Enum.split_with(parsed, fn s ->
          is_number(Map.get(s, :in_octets)) or is_number(Map.get(s, :out_octets))
        end)

      rated_counters = derive_in_memory_counter_rates(counter_samples)

      all = filter_window(direct_samples ++ rated_counters, window_start, window_end)

      {:ok, all}
    end
  end

  defp parse_sample_timestamps(samples) do
    samples
    |> Enum.reduce_while({:ok, []}, fn sample, {:ok, acc} ->
      case to_unix_microseconds(Map.get(sample, :timestamp)) do
        {:ok, unix_us} ->
          unix = Integer.floor_div(unix_us, 1_000_000)

          {:cont,
           {:ok,
            [
              sample
              |> Map.put(:_unix, unix)
              |> Map.put(:_unix_us, unix_us)
              | acc
            ]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp derive_in_memory_counter_rates([]), do: []

  defp derive_in_memory_counter_rates(samples) do
    in_rows =
      samples
      |> Enum.filter(&is_number(Map.get(&1, :in_octets)))
      |> derive_directional_counter_series(:in_octets, :in_bps)

    out_rows =
      samples
      |> Enum.filter(&is_number(Map.get(&1, :out_octets)))
      |> derive_directional_counter_series(:out_octets, :out_bps)

    in_rows ++ out_rows
  end

  defp derive_directional_counter_series(rows, counter_key, rate_key) do
    rows
    |> Enum.group_by(& &1.port_key)
    |> Enum.flat_map(fn {_port_key, port_rows} ->
      sorted = Enum.sort_by(port_rows, & &1._unix_us)

      {rated, _prev, _known_anchor} =
        Enum.reduce(sorted, {[], nil, nil}, fn cur, {acc, prev, prev_known_anchor} ->
          cur_anchor = sample_reset_anchor(cur)
          next_known_anchor = cur_anchor || prev_known_anchor

          next_acc =
            if prev do
              elapsed_ms = div(cur._unix_us - prev._unix_us, 1_000)
              elapsed = elapsed_ms / 1000.0

              case counter_rate(Map.get(cur, counter_key), Map.get(prev, counter_key), elapsed,
                     counter_width: Map.get(cur, :counter_width),
                     scale: Map.get(cur, :scale),
                     max_rate_per_second: Map.get(cur, :max_rate_per_second),
                     reset_anchor: cur_anchor,
                     previous_reset_anchor: prev_known_anchor
                   ) do
                nil ->
                  acc

                octets_per_sec ->
                  [
                    Map.put(
                      %{
                        timestamp: cur.timestamp,
                        _unix: cur._unix,
                        _unix_us: cur._unix_us,
                        port_key: cur.port_key
                      },
                      rate_key,
                      octets_per_sec * 8.0
                    )
                    | acc
                  ]
              end
            else
              acc
            end

          {next_acc, cur, next_known_anchor}
        end)

      Enum.reverse(rated)
    end)
  end

  defp sample_reset_anchor(sample) do
    normalize_anchor(
      Map.get(sample, :reset_anchor) ||
        case Map.get(sample, :metadata) do
          %{} = meta -> Map.get(meta, "reset_anchor") || Map.get(meta, :reset_anchor)
          _ -> nil
        end
    )
  end

  defp filter_window(samples, nil, nil), do: samples

  defp filter_window(samples, window_start, window_end) do
    start_us = if window_start, do: DateTime.to_unix(window_start, :microsecond)
    end_us = if window_end, do: DateTime.to_unix(window_end, :microsecond)

    Enum.filter(samples, fn s ->
      after_start? = is_nil(start_us) or s._unix_us >= start_us
      before_end? = is_nil(end_us) or s._unix_us < end_us
      after_start? and before_end?
    end)
  end

  defp bucket_overlap_seconds(_bucket_ts, nil, nil), do: @bucket_seconds * 1.0

  defp bucket_overlap_seconds(bucket_ts, window_start, window_end) do
    bucket_start_us = bucket_ts * 1_000_000
    bucket_end_us = (bucket_ts + @bucket_seconds) * 1_000_000

    win_start_us =
      if window_start, do: DateTime.to_unix(window_start, :microsecond), else: bucket_start_us

    win_end_us =
      if window_end, do: DateTime.to_unix(window_end, :microsecond), else: bucket_end_us

    overlap_us = max(0, min(bucket_end_us, win_end_us) - max(bucket_start_us, win_start_us))
    overlap_us / 1_000_000.0
  end

  defp build_port_buckets(samples, member_ports, member_filter?) do
    samples
    |> Enum.filter(fn sample ->
      not member_filter? or MapSet.member?(member_ports, sample.port_key)
    end)
    |> Enum.group_by(fn sample ->
      bucket_ts = div(sample._unix, @bucket_seconds) * @bucket_seconds
      {bucket_ts, sample.port_key}
    end)
    |> Enum.reduce(%{}, fn {key, port_samples}, acc ->
      in_rates = Enum.flat_map(port_samples, &extract_rate(&1, :in))
      out_rates = Enum.flat_map(port_samples, &extract_rate(&1, :out))

      if in_rates == [] and out_rates == [] do
        acc
      else
        mean_in = if in_rates == [], do: 0.0, else: Enum.sum(in_rates) / length(in_rates)
        mean_out = if out_rates == [], do: 0.0, else: Enum.sum(out_rates) / length(out_rates)
        Map.put(acc, key, {mean_in, mean_out})
      end
    end)
  end

  defp extract_rate(sample, :in) do
    elapsed = Map.get(sample, :elapsed_seconds) || @bucket_seconds

    cond do
      is_number(Map.get(sample, :in_bps)) ->
        [max(sample.in_bps * 1.0, 0.0)]

      is_number(Map.get(sample, :in_octets_delta)) and elapsed > 0 ->
        [max(sample.in_octets_delta * 8.0 / elapsed, 0.0)]

      true ->
        []
    end
  end

  defp extract_rate(sample, :out) do
    elapsed = Map.get(sample, :elapsed_seconds) || @bucket_seconds

    cond do
      is_number(Map.get(sample, :out_bps)) ->
        [max(sample.out_bps * 1.0, 0.0)]

      is_number(Map.get(sample, :out_octets_delta)) and elapsed > 0 ->
        [max(sample.out_octets_delta * 8.0 / elapsed, 0.0)]

      true ->
        []
    end
  end

  defp to_unix_microseconds(%DateTime{} = dt), do: {:ok, DateTime.to_unix(dt, :microsecond)}

  defp to_unix_microseconds(%NaiveDateTime{} = ndt),
    do: {:ok, ndt |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)}

  defp to_unix_microseconds(unix) when is_integer(unix), do: {:ok, unix * 1_000_000}

  defp to_unix_microseconds(bin) when is_binary(bin) do
    case DateTime.from_iso8601(bin) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :microsecond)}
      _ -> {:error, {:invalid_timestamp, bin}}
    end
  end

  defp to_unix_microseconds(other), do: {:error, {:invalid_timestamp, other}}

  defp select_direction(in_bps, out_bps, "max_in_out_5m"), do: max(in_bps, out_bps)
  defp select_direction(in_bps, out_bps, "combined_5m"), do: in_bps + out_bps
  defp select_direction(in_bps, _out_bps, "in_only_5m"), do: in_bps
  defp select_direction(_in_bps, out_bps, "out_only_5m"), do: out_bps

  defp average_non_neg([]), do: 0

  defp average_non_neg(values),
    do: values |> Enum.sum() |> Kernel./(length(values)) |> round_non_neg()

  defp round_non_neg(value) when is_number(value), do: value |> max(0) |> round()
  defp round_non_neg(_), do: 0

  defp escape_sql(str), do: String.replace(to_string(str), "'", "''")

  defp empty_link_summary(port_key) do
    %{
      port_key: port_key,
      now_in_bps: 0,
      now_out_bps: 0,
      avg_in_bps: 0,
      avg_out_bps: 0,
      max_in_bps: 0,
      max_out_bps: 0,
      p95_in_bps: 0,
      p95_out_bps: 0,
      p95_billable_bps: 0,
      total_in_bytes: 0,
      total_out_bytes: 0,
      series: []
    }
  end
end
