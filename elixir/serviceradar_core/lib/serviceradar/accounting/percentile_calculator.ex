defmodule ServiceRadar.Accounting.PercentileCalculator do
  @moduledoc """
  Deterministic exact discrete nearest-rank 95th-percentile billing engine.

  Enforces one canonical 4-step convention reproduced identically across CNPG
  and StarRocks:

    1. Align samples to 5-minute UTC buckets (`floor(unix_s / 300) * 300`) and
       compute each member port's mean `in_bps` and `out_bps` (`AVG(in_bps)`,
       `AVG(out_bps)`, or counter octet delta `* 8 / 300s`). Raw rate samples
       within a port-bucket are never summed.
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

  @bucket_seconds 300
  @valid_methods ~w(max_in_out_5m combined_5m in_only_5m out_only_5m)

  @type calculation_method :: String.t()

  @type sample :: %{
          required(:timestamp) => DateTime.t() | integer(),
          required(:port_key) => String.t(),
          optional(:in_bps) => number() | nil,
          optional(:out_bps) => number() | nil,
          optional(:in_octets_delta) => number() | nil,
          optional(:out_octets_delta) => number() | nil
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

  @doc "Supported canonical 95th-percentile calculation methods."
  @spec valid_methods() :: [String.t()]
  def valid_methods, do: @valid_methods

  @doc "Returns true when `method` is a canonical calculation method."
  @spec valid_method?(term()) :: boolean()
  def valid_method?(method), do: method in @valid_methods

  @doc """
  Exact discrete nearest-rank 95th percentile at 1-based index `ceil(0.95 * N)`.
  Returns `0` for an empty list.
  """
  @spec exact_p95([number()]) :: non_neg_integer()
  def exact_p95([]), do: 0

  def exact_p95(values) when is_list(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    # Exact integer ceiling of 95/100 * N to avoid IEEE-754 float drift
    # (e.g. 0.95 * 20 = 19.000000000000004 in some runtimes).
    rank = div(95 * n + 99, 100)
    index = max(0, min(n - 1, rank - 1))

    sorted
    |> Enum.at(index)
    |> round_non_neg()
  end

  @doc """
  Computes exact 95th-percentile billing totals over raw port samples.

  Options:
    * `:calculation_method` - default `"max_in_out_5m"`
    * `:commitment_bps` - default `0`
    * `:member_ports` - list of expected member `port_key` strings (used for
      `incomplete_bucket_count`)
    * `:expected_bucket_count` - explicit expected bucket count (defaults to
      observed bucket count if omitted)
  """
  @spec compute([sample()], keyword()) :: {:ok, result()} | {:error, {:invalid_method, term()}}
  def compute(samples, opts \\ []) when is_list(samples) do
    method = Keyword.get(opts, :calculation_method, "max_in_out_5m")

    if valid_method?(method) do
      commitment_bps = opts |> Keyword.get(:commitment_bps, 0) |> round_non_neg()
      member_ports = opts |> Keyword.get(:member_ports, []) |> MapSet.new()
      member_filter? = MapSet.size(member_ports) > 0
      expected_members = if member_filter?, do: MapSet.size(member_ports), else: 0

      port_buckets = build_port_buckets(samples, member_ports, member_filter?)

      buckets =
        port_buckets
        |> Enum.group_by(fn {{bucket_ts, _port_key}, _rates} -> bucket_ts end)
        |> Enum.sort_by(fn {bucket_ts, _entries} -> bucket_ts end)
        |> Enum.map(fn {bucket_ts, entries} ->
          in_bps =
            entries
            |> Enum.map(fn {_k, {port_in, _port_out}} -> port_in end)
            |> Enum.sum()

          out_bps =
            entries
            |> Enum.map(fn {_k, {_port_in, port_out}} -> port_out end)
            |> Enum.sum()

          observed_members = length(entries)
          incomplete? = expected_members > 0 and observed_members < expected_members
          selected = select_direction(in_bps, out_bps, method)

          %{
            bucket_start: bucket_ts,
            timestamp: bucket_ts |> DateTime.from_unix!() |> DateTime.to_iso8601(),
            in_bps: round_non_neg(in_bps),
            out_bps: round_non_neg(out_bps),
            selected_bps: round_non_neg(selected),
            observed_members: observed_members,
            incomplete?: incomplete?
          }
        end)

      observed_count = length(buckets)

      expected_count =
        case Keyword.get(opts, :expected_bucket_count) do
          n when is_integer(n) and n >= observed_count -> n
          _ -> observed_count
        end

      incomplete_count = Enum.count(buckets, & &1.incomplete?)

      in_series = Enum.map(buckets, & &1.in_bps)
      out_series = Enum.map(buckets, & &1.out_bps)
      selected_series = Enum.map(buckets, & &1.selected_bps)

      p95_in = exact_p95(in_series)
      p95_out = exact_p95(out_series)
      p95_billable = exact_p95(selected_series)

      avg_in = average_non_neg(in_series)
      avg_out = average_non_neg(out_series)
      max_in = if in_series == [], do: 0, else: Enum.max(in_series)
      max_out = if out_series == [], do: 0, else: Enum.max(out_series)

      # Each 5-minute bucket carries mean bps * 300s / 8 bytes.
      total_in_bytes =
        Enum.reduce(in_series, 0, fn bps, acc -> acc + div(bps * @bucket_seconds, 8) end)

      total_out_bytes =
        Enum.reduce(out_series, 0, fn bps, acc -> acc + div(bps * @bucket_seconds, 8) end)

      overage_bps = max(0, p95_billable - commitment_bps)
      headroom_bps = max(0, commitment_bps - p95_billable)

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
         series: buckets
       }}
    else
      {:error, {:invalid_method, method}}
    end
  end

  @doc """
  Computes per-link and combined `Now`, `Avg`, `Max`, `95th`, and `Total`
  summary metrics for a backbone capacity group.
  """
  @spec aggregate_backbone([sample()], keyword()) :: map()
  def aggregate_backbone(samples, opts \\ []) when is_list(samples) do
    method = Keyword.get(opts, :calculation_method, "max_in_out_5m")
    member_ports = opts |> Keyword.get(:member_ports, []) |> Enum.uniq()

    {:ok, combined} = compute(samples, calculation_method: method, member_ports: member_ports)

    by_port =
      samples
      |> Enum.group_by(& &1.port_key)
      |> Map.new(fn {port_key, port_samples} ->
        {:ok, stats} = compute(port_samples, calculation_method: method, member_ports: [port_key])
        last = List.last(stats.series)

        {port_key,
         %{
           port_key: port_key,
           now_in_bps: if(last, do: last.in_bps, else: 0),
           now_out_bps: if(last, do: last.out_bps, else: 0),
           avg_in_bps: stats.avg_in_bps,
           avg_out_bps: stats.avg_out_bps,
           max_in_bps: stats.max_in_bps,
           max_out_bps: stats.max_out_bps,
           p95_in_bps: stats.p95_in_bps,
           p95_out_bps: stats.p95_out_bps,
           p95_billable_bps: stats.p95_billable_bps,
           total_in_bytes: stats.total_in_bytes,
           total_out_bytes: stats.total_out_bytes
         }}
      end)

    last_combined = List.last(combined.series)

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
  nearest-rank 95th percentile (`percentile_disc(0.95)`) over per-port 5-minute
  mean buckets summed across member ports.
  """
  @spec cnpg_percentile_sql(calculation_method()) :: String.t()
  def cnpg_percentile_sql(method \\ "max_in_out_5m") when method in @valid_methods do
    dir_expr = cnpg_direction_expr(method)

    """
    WITH port_buckets AS (
      SELECT
        to_timestamp(floor(extract(epoch FROM timestamp) / 300) * 300) AS bucket_ts,
        device_uid,
        interface_uid,
        AVG(in_bps) AS port_in_bps,
        AVG(out_bps) AS port_out_bps
      FROM platform.timeseries_metrics
      WHERE timestamp >= $1
        AND timestamp < $2
        AND (device_uid, interface_uid) IN (
          SELECT device_uid, interface_uid
          FROM platform.billing_port_members
          WHERE billing_account_id = $3 AND active = true
        )
      GROUP BY 1, 2, 3
    ),
    summed AS (
      SELECT
        bucket_ts,
        SUM(port_in_bps) AS bucket_in_bps,
        SUM(port_out_bps) AS bucket_out_bps,
        COUNT(*) AS observed_members
      FROM port_buckets
      GROUP BY bucket_ts
    ),
    selected AS (
      SELECT
        bucket_ts,
        bucket_in_bps,
        bucket_out_bps,
        #{dir_expr} AS selected_bps,
        observed_members
      FROM summed
    )
    SELECT
      COALESCE(percentile_disc(0.95) WITHIN GROUP (ORDER BY bucket_in_bps), 0)::bigint AS p95_in_bps,
      COALESCE(percentile_disc(0.95) WITHIN GROUP (ORDER BY bucket_out_bps), 0)::bigint AS p95_out_bps,
      COALESCE(percentile_disc(0.95) WITHIN GROUP (ORDER BY selected_bps), 0)::bigint AS p95_billable_bps,
      COUNT(*)::int AS observed_bucket_count,
      COALESCE(SUM(bucket_in_bps * 300 / 8), 0)::bigint AS total_in_bytes,
      COALESCE(SUM(bucket_out_bps * 300 / 8), 0)::bigint AS total_out_bytes
    FROM selected
    """
  end

  @doc """
  Generates the canonical StarRocks SQL statement computing exact discrete
  nearest-rank 95th percentile using `ROW_NUMBER()` at `CEIL(0.95 * COUNT(*))`.
  """
  @spec starrocks_percentile_sql(calculation_method()) :: String.t()
  def starrocks_percentile_sql(method \\ "max_in_out_5m") when method in @valid_methods do
    dir_expr = starrocks_direction_expr(method)

    """
    WITH port_buckets AS (
      SELECT
        FROM_UNIXTIME(FLOOR(UNIX_TIMESTAMP(`timestamp`) / 300) * 300) AS bucket_ts,
        device_id,
        if_index,
        AVG(in_bps) AS port_in_bps,
        AVG(out_bps) AS port_out_bps
      FROM serviceradar.timeseries_metrics
      WHERE `timestamp` >= ?
        AND `timestamp` < ?
      GROUP BY 1, 2, 3
    ),
    summed AS (
      SELECT
        bucket_ts,
        SUM(port_in_bps) AS bucket_in_bps,
        SUM(port_out_bps) AS bucket_out_bps,
        COUNT(*) AS observed_members
      FROM port_buckets
      GROUP BY bucket_ts
    ),
    selected AS (
      SELECT
        bucket_ts,
        bucket_in_bps,
        bucket_out_bps,
        #{dir_expr} AS selected_bps,
        ROW_NUMBER() OVER (ORDER BY bucket_in_bps ASC) AS rn_in,
        ROW_NUMBER() OVER (ORDER BY bucket_out_bps ASC) AS rn_out,
        ROW_NUMBER() OVER (ORDER BY #{dir_expr} ASC) AS rn_sel,
        COUNT(*) OVER () AS bucket_n
      FROM summed
    )
    SELECT
      COALESCE(MAX(CASE WHEN rn_in = CEIL(0.95 * bucket_n) THEN bucket_in_bps END), 0) AS p95_in_bps,
      COALESCE(MAX(CASE WHEN rn_out = CEIL(0.95 * bucket_n) THEN bucket_out_bps END), 0) AS p95_out_bps,
      COALESCE(MAX(CASE WHEN rn_sel = CEIL(0.95 * bucket_n) THEN selected_bps END), 0) AS p95_billable_bps,
      COALESCE(MAX(bucket_n), 0) AS observed_bucket_count,
      COALESCE(SUM(bucket_in_bps * 300 / 8), 0) AS total_in_bytes,
      COALESCE(SUM(bucket_out_bps * 300 / 8), 0) AS total_out_bytes
    FROM selected
    """
  end

  defp cnpg_direction_expr("max_in_out_5m"), do: "GREATEST(bucket_in_bps, bucket_out_bps)"
  defp cnpg_direction_expr("combined_5m"), do: "(bucket_in_bps + bucket_out_bps)"
  defp cnpg_direction_expr("in_only_5m"), do: "bucket_in_bps"
  defp cnpg_direction_expr("out_only_5m"), do: "bucket_out_bps"

  defp starrocks_direction_expr("max_in_out_5m"), do: "GREATEST(bucket_in_bps, bucket_out_bps)"
  defp starrocks_direction_expr("combined_5m"), do: "(bucket_in_bps + bucket_out_bps)"
  defp starrocks_direction_expr("in_only_5m"), do: "bucket_in_bps"
  defp starrocks_direction_expr("out_only_5m"), do: "bucket_out_bps"

  defp build_port_buckets(samples, member_ports, member_filter?) do
    samples
    |> Enum.filter(fn sample ->
      not member_filter? or MapSet.member?(member_ports, sample.port_key)
    end)
    |> Enum.group_by(fn sample ->
      bucket_ts = align_bucket(sample.timestamp)
      {bucket_ts, sample.port_key}
    end)
    |> Map.new(fn {key, port_samples} ->
      in_rates = Enum.map(port_samples, &sample_rate(&1, :in))
      out_rates = Enum.map(port_samples, &sample_rate(&1, :out))

      mean_in = Enum.sum(in_rates) / max(length(in_rates), 1)
      mean_out = Enum.sum(out_rates) / max(length(out_rates), 1)

      {key, {mean_in, mean_out}}
    end)
  end

  defp align_bucket(%DateTime{} = dt) do
    unix = DateTime.to_unix(dt, :second)
    div(unix, @bucket_seconds) * @bucket_seconds
  end

  defp align_bucket(unix) when is_integer(unix) do
    div(unix, @bucket_seconds) * @bucket_seconds
  end

  defp sample_rate(sample, :in) do
    cond do
      is_number(Map.get(sample, :in_bps)) ->
        max(sample.in_bps * 1.0, 0.0)

      is_number(Map.get(sample, :in_octets_delta)) ->
        max(sample.in_octets_delta * 8.0 / @bucket_seconds, 0.0)

      true ->
        0.0
    end
  end

  defp sample_rate(sample, :out) do
    cond do
      is_number(Map.get(sample, :out_bps)) ->
        max(sample.out_bps * 1.0, 0.0)

      is_number(Map.get(sample, :out_octets_delta)) ->
        max(sample.out_octets_delta * 8.0 / @bucket_seconds, 0.0)

      true ->
        0.0
    end
  end

  defp select_direction(in_bps, out_bps, "max_in_out_5m"), do: max(in_bps, out_bps)
  defp select_direction(in_bps, out_bps, "combined_5m"), do: in_bps + out_bps
  defp select_direction(in_bps, _out_bps, "in_only_5m"), do: in_bps
  defp select_direction(_in_bps, out_bps, "out_only_5m"), do: out_bps

  defp average_non_neg([]), do: 0

  defp average_non_neg(values),
    do: values |> Enum.sum() |> Kernel./(length(values)) |> round_non_neg()

  defp round_non_neg(value) when is_number(value), do: value |> max(0) |> round()
  defp round_non_neg(_), do: 0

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
      total_out_bytes: 0
    }
  end
end
