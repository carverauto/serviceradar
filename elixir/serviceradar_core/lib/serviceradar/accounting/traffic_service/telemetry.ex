defmodule ServiceRadar.Accounting.TrafficService.Telemetry do
  @moduledoc false

  alias ServiceRadar.Accounting.PercentileCalculator
  alias ServiceRadar.Accounting.TrafficService.Accounts
  alias ServiceRadar.Accounting.TrafficService.Support
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.MetricConsumers
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo

  @bucket_seconds PercentileCalculator.bucket_seconds()
  @lookback_seconds PercentileCalculator.lookback_seconds()

  @doc """
  Computes aggregated backbone capacity series (per-link and combined) and
  `Now/Avg/Max/95th/Total` summary table for a backbone group on the active backend.
  """
  @spec backbone_group_series(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def backbone_group_series(group_id, %DateTime{} = start_dt, %DateTime{} = end_dt, opts \\ []) do
    with :ok <- Support.validate_positive_window(start_dt, end_dt),
         {:ok, group} <- Accounts.get_backbone_group(group_id, opts) do
      ports = Map.get(group.members || %{}, "ports", [])
      member_keys = Enum.map(ports, &Support.port_key_from_map/1)

      with {:ok, samples} <- fetch_port_bucket_samples(ports, start_dt, end_dt, opts) do
        agg =
          PercentileCalculator.aggregate_backbone(samples,
            member_ports: member_keys,
            window_start: start_dt,
            window_end: end_dt
          )

        {:ok,
         Map.merge(agg, %{
           group_id: group.id,
           group_name: group.name,
           window_start: DateTime.to_iso8601(start_dt),
           window_end: DateTime.to_iso8601(end_dt)
         })}
      end
    end
  end

  @doc """
  Returns dual-axis interface traffic (bps) paired with packet errors and
  discards (err/s) derived from cumulative SNMP counters for a single
  `(device_uid, interface_uid)` pair.
  """
  @spec dual_axis_interface_series(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def dual_axis_interface_series(
        interface_uid,
        %DateTime{} = start_dt,
        %DateTime{} = end_dt,
        opts \\ []
      )
      when is_binary(interface_uid) do
    with :ok <- Support.validate_positive_window(start_dt, end_dt),
         {:ok, device_uid} <- Support.require_device_uid(Keyword.get(opts, :device_uid)),
         {:ok, points} <-
           fetch_dual_axis_points(device_uid, interface_uid, start_dt, end_dt, opts) do
      {:ok,
       %{
         device_uid: device_uid,
         interface_uid: interface_uid,
         window_start: DateTime.to_iso8601(start_dt),
         window_end: DateTime.to_iso8601(end_dt),
         points: points
       }}
    end
  end

  @spec fetch_port_bucket_samples([map()], DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def fetch_port_bucket_samples([], _start_dt, _end_dt, _opts), do: {:ok, []}

  def fetch_port_bucket_samples(ports, start_dt, end_dt, opts) do
    lookback_start = DateTime.shift(start_dt, second: -@lookback_seconds)

    res =
      case Support.active_backend(opts) do
        :starrocks ->
          sql =
            PercentileCalculator.starrocks_port_bucket_series_sql(
              member_ports: ports,
              lookback_start: lookback_start,
              period_start: start_dt,
              period_end: end_dt
            )

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          sql = PercentileCalculator.cnpg_port_bucket_series_sql(member_ports: ports)
          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [lookback_start, start_dt, end_dt])
      end

    with {:ok, %{rows: rows}} <- res do
      parse_port_bucket_rows(rows, start_dt)
    end
  end

  defp parse_port_bucket_rows(rows, start_dt) do
    start_bucket_unix =
      Integer.floor_div(DateTime.to_unix(start_dt, :second), @bucket_seconds) * @bucket_seconds

    rows
    |> Enum.reduce_while({:ok, []}, fn [ts, port_key, in_bps, out_bps], {:ok, acc} ->
      case Support.parse_telemetry_datetime(ts) do
        {:ok, dt} ->
          effective_ts =
            if DateTime.to_unix(dt, :second) == start_bucket_unix and
                 DateTime.before?(dt, start_dt) do
              start_dt
            else
              dt
            end

          sample = %{
            timestamp: effective_ts,
            port_key: to_string(port_key),
            in_bps: Support.to_number(in_bps),
            out_bps: Support.to_number(out_bps)
          }

          {:cont, {:ok, [sample | acc]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_dual_axis_points(device_uid, interface_uid, start_dt, end_dt, opts) do
    lookback_start = DateTime.shift(start_dt, second: -@lookback_seconds)

    metrics_sql =
      "'ifHCInOctets','ifHCOutOctets','ifInOctets','ifOutOctets','ifInErrors','ifOutErrors','ifInDiscards','ifOutDiscards'"

    res =
      case Support.active_backend(opts) do
        :starrocks ->
          sql =
            starrocks_dual_axis_sql(
              metrics_sql,
              device_uid,
              interface_uid,
              lookback_start,
              start_dt,
              end_dt
            )

          query_fn = Keyword.get(opts, :starrocks_query_fn, &StarRocksQuery.execute/1)
          query_fn.(sql)

        :cnpg ->
          sql = cnpg_dual_axis_sql(metrics_sql)
          query_fn = Keyword.get(opts, :cnpg_query_fn, &Repo.query/2)
          query_fn.(sql, [device_uid, interface_uid, lookback_start, start_dt, end_dt])
      end

    with {:ok, %{rows: rows}} <- res do
      build_dual_axis_points(rows)
    end
  end

  defp starrocks_dual_axis_sql(
         metrics_sql,
         device_uid,
         interface_uid,
         lookback_start,
         start_dt,
         end_dt
       ) do
    elapsed = "TIMESTAMPDIFF(MILLISECOND, previous_timestamp, `timestamp`) / 1000.0"
    rate_expr = MetricConsumers.counter_rate_sql(elapsed)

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
        CAST(get_json_string(metadata, '$.max_counter_rate_per_second') AS DOUBLE) AS max_rate_per_second
      FROM #{StarRocksEnv.table("timeseries_metrics")}
      WHERE metric_type = 'snmp'
        AND split_part(metric_name, '::', 1) IN (#{metrics_sql})
        AND device_id = '#{Support.escape_sql(device_uid)}'
        AND get_json_string(tags, '$.interface_uid') = '#{Support.escape_sql(interface_uid)}'
        AND `timestamp` >= '#{Support.iso_utc(lookback_start)}'
        AND `timestamp` < '#{Support.iso_utc(end_dt)}'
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
        base_metric,
        CASE
          WHEN is_delta THEN
            CASE
              WHEN value >= 0 THEN (value * scale) / COALESCE(NULLIF(#{elapsed}, 0), 300.0)
              ELSE NULL
            END
          WHEN reset_anchor IS NOT NULL AND (
            LOWER(reset_anchor) IN ('reconnect', 'gap', 'reset', 'true', '1')
            OR (previous_reset_anchor IS NOT NULL AND reset_anchor <> previous_reset_anchor)
          ) THEN NULL
          WHEN previous_value IS NOT NULL AND `timestamp` > previous_timestamp AND value >= 0 AND previous_value >= 0 THEN
            (#{rate_expr}) * scale
          ELSE NULL
        END AS rate_per_sec
      FROM with_prev_anchor
      WHERE `timestamp` >= '#{Support.iso_utc(start_dt)}' AND `timestamp` < '#{Support.iso_utc(end_dt)}'
    )
    SELECT bucket_ts, base_metric, AVG(rate_per_sec) AS avg_rate
    FROM rated
    WHERE rate_per_sec IS NOT NULL
    GROUP BY bucket_ts, base_metric
    ORDER BY bucket_ts ASC
    """
  end

  defp cnpg_dual_axis_sql(metrics_sql) do
    elapsed =
      "FLOOR(EXTRACT(EPOCH FROM (timestamp - previous_timestamp)) * 1000)::double precision / 1000.0"

    rate_expr = MetricConsumers.counter_rate_sql(elapsed)

    """
    WITH matched_raw AS (
      SELECT
        timestamp,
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
        NULLIF(metadata->>'reset_anchor', '') AS reset_anchor,
        CASE
          WHEN (metadata->>'max_counter_rate_per_second') ~ '^[0-9]+(\\.[0-9]+)?$'
            THEN (metadata->>'max_counter_rate_per_second')::double precision
          ELSE NULL
        END AS max_rate_per_second
      FROM platform.timeseries_metrics
      WHERE metric_type = 'snmp'
        AND split_part(metric_name, '::', 1) IN (#{metrics_sql})
        AND device_id = $1
        AND tags->>'interface_uid' = $2
        AND timestamp >= $3
        AND timestamp < $5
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
        base_metric,
        CASE
          WHEN is_delta THEN
            CASE
              WHEN value >= 0 THEN (value * scale) / COALESCE(NULLIF(#{elapsed}, 0), 300.0)
              ELSE NULL
            END
          WHEN reset_anchor IS NOT NULL AND (
            LOWER(reset_anchor) IN ('reconnect', 'gap', 'reset', 'true', '1')
            OR (previous_reset_anchor IS NOT NULL AND reset_anchor <> previous_reset_anchor)
          ) THEN NULL
          WHEN previous_value IS NOT NULL AND timestamp > previous_timestamp AND value >= 0 AND previous_value >= 0 THEN
            (#{rate_expr}) * scale
          ELSE NULL
        END AS rate_per_sec
      FROM with_prev_anchor
      WHERE timestamp >= $4 AND timestamp < $5
    )
    SELECT bucket_ts, base_metric, AVG(rate_per_sec) AS avg_rate
    FROM rated
    WHERE rate_per_sec IS NOT NULL
    GROUP BY bucket_ts, base_metric
    ORDER BY bucket_ts ASC
    """
  end

  defp build_dual_axis_points(rows) do
    rows
    |> Enum.reduce_while({:ok, %{}}, fn [ts, name, val], {:ok, acc} ->
      case Support.parse_telemetry_datetime(ts) do
        {:ok, dt} ->
          iso = DateTime.to_iso8601(dt)
          base = PercentileCalculator.normalize_metric_name(name)
          entry = Map.put(Map.get(acc, iso, %{}), base, Support.to_number(val))
          {:cont, {:ok, Map.put(acc, iso, entry)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, grouped} ->
        points =
          grouped
          |> Enum.sort_by(fn {ts, _} -> ts end)
          |> Enum.map(fn {ts, map} ->
            in_octets_s = Map.get(map, "ifHCInOctets", Map.get(map, "ifInOctets", 0.0))
            out_octets_s = Map.get(map, "ifHCOutOctets", Map.get(map, "ifOutOctets", 0.0))

            %{
              timestamp: ts,
              in_bps: round(max(in_octets_s * 8.0, 0.0)),
              out_bps: round(max(out_octets_s * 8.0, 0.0)),
              in_errors_per_sec: Float.round(max(Map.get(map, "ifInErrors", 0.0), 0.0), 4),
              out_errors_per_sec: Float.round(max(Map.get(map, "ifOutErrors", 0.0), 0.0), 4),
              in_discards_per_sec: Float.round(max(Map.get(map, "ifInDiscards", 0.0), 0.0), 4),
              out_discards_per_sec: Float.round(max(Map.get(map, "ifOutDiscards", 0.0), 0.0), 4)
            }
          end)

        {:ok, points}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
