defmodule ServiceRadar.Accounting.PercentileCalculator.SQL do
  @moduledoc """
  Canonical CNPG (`percentile_disc(0.95)`) and StarRocks (`ROW_NUMBER()` +
  `CEIL(0.95 * bucket_n)`) SQL builders enforcing exact discrete nearest-rank
  95th-percentile parity across both telemetry backends.
  """

  alias ServiceRadar.Accounting.PercentileCalculator.Buckets
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.MetricConsumers

  @valid_methods Buckets.valid_methods()
  @in_octet_metrics ~w(ifHCInOctets ifInOctets)
  @out_octet_metrics ~w(ifHCOutOctets ifOutOctets)
  @all_octet_metrics @in_octet_metrics ++ @out_octet_metrics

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

        {"(device_id = '#{dev}' AND #{iface_cond})", "'#{dev}:#{iface}'"}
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

  defp escape_sql(str), do: String.replace(to_string(str), "'", "''")
end
