defmodule ServiceRadar.Routing.Queries.BfdTelemetry do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BfdFlapTracker
  alias ServiceRadar.Routing.Queries.Helpers

  @spec bfd_health_summary(keyword() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def bfd_health_summary(filters_or_opts \\ %{}, opts \\ []) do
    {filters, opts} = split_summary_args(filters_or_opts, opts)
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {where_sql, filter_params} = build_bfd_filter_where(filters, 2)

    sql = """
    SELECT
      COALESCE(NULLIF(d.os->>'name', ''), NULLIF(d.vendor_name, ''), 'Unknown OS') AS os_name,
      COUNT(*)::bigint AS total,
      COUNT(*) FILTER (WHERE lower(s.state) = 'up')::bigint AS up_count,
      COUNT(*) FILTER (WHERE lower(s.state) <> 'up')::bigint AS down_count,
      COUNT(*) FILTER (WHERE s.is_flapping)::bigint AS flapping_count,
      COALESCE(SUM(s.flaps_1h), 0)::bigint AS flaps_1h,
      COALESCE(SUM(s.flaps_24h), 0)::bigint AS flaps_24h
    FROM #{BfdFlapTracker.live_sessions_from_sql("$1")}
    LEFT JOIN platform.ocsf_devices d ON d.uid = s.device_uid
    #{where_sql}
    GROUP BY 1
    ORDER BY flapping_count DESC, down_count DESC, total DESC
    """

    with {:ok, %{rows: rows}} <- Helpers.safe_query(repo, sql, [now | filter_params]),
         {:ok, periods} <- fetch_bfd_period_telemetry(filters, opts) do
      by_os =
        Enum.map(rows, fn [os_name, total, up, down, flapping, f1h, f24h] ->
          %{
            os_name: os_name,
            total: total || 0,
            up: up || 0,
            down: down || 0,
            flapping: flapping || 0,
            flaps_1h: f1h || 0,
            flaps_24h: f24h || 0
          }
        end)

      totals =
        Enum.reduce(
          by_os,
          %{total: 0, up: 0, down: 0, flapping: 0, flaps_1h: 0, flaps_24h: 0},
          fn row, acc ->
            %{
              total: acc.total + row.total,
              up: acc.up + row.up,
              down: acc.down + row.down,
              flapping: acc.flapping + row.flapping,
              flaps_1h: acc.flaps_1h + row.flaps_1h,
              flaps_24h: acc.flaps_24h + row.flaps_24h
            }
          end
        )

      {:ok, %{totals: totals, by_os: by_os, periods: periods}}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_query_result, other}}
    end
  end

  @spec bfd_session_key(map()) :: {String.t(), String.t(), String.t(), String.t(), String.t()}
  def bfd_session_key(session) when is_map(session) do
    {
      to_string(Map.get(session, :device_uid) || Map.get(session, "device_uid") || ""),
      Helpers.normalize_vrf(Map.get(session, :vrf) || Map.get(session, "vrf")),
      to_string(Map.get(session, :local_ip) || Map.get(session, "local_ip") || ""),
      to_string(Map.get(session, :remote_ip) || Map.get(session, "remote_ip") || ""),
      to_string(Map.get(session, :interface_name) || Map.get(session, "interface_name") || "")
    }
  end

  @spec empty_bfd_periods() :: [map()]
  def empty_bfd_periods do
    [
      %{period: "1h", up: 0, down: 0, flaps: 0},
      %{period: "24h", up: 0, down: 0, flaps: 0},
      %{period: "7d", up: 0, down: 0, flaps: 0}
    ]
  end

  @spec bfd_session_timelines([map()], keyword()) ::
          {:ok, %{{String.t(), String.t(), String.t(), String.t(), String.t()} => [map()]}}
          | {:error, term()}
  def bfd_session_timelines(sessions, opts \\ []) when is_list(sessions) do
    keys = sessions |> Enum.map(&bfd_session_key/1) |> Enum.uniq()
    device_uids = keys |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == "")) |> Enum.uniq()

    if device_uids == [] do
      {:ok, %{}}
    else
      with {:ok, rows} <- fetch_bfd_session_timeline_rows(device_uids, opts) do
        key_set = MapSet.new(keys)
        acc_init = Map.new(keys, fn k -> {k, zero_period_counts()} end)

        counts_by_key =
          Enum.reduce(rows, acc_init, fn
            [dev, vrf, local_ip, remote_ip, if_name | period_vals], acc ->
              exact_key =
                {to_string(dev || ""), Helpers.normalize_vrf(vrf), to_string(local_ip || ""),
                 to_string(remote_ip || ""), to_string(if_name || "")}

              if MapSet.member?(key_set, exact_key) do
                Map.update(
                  acc,
                  exact_key,
                  zero_period_counts(),
                  &add_period_counts(&1, period_vals)
                )
              else
                acc
              end

            _, acc ->
              acc
          end)

        {:ok, Map.new(counts_by_key, fn {k, counts} -> {k, period_counts_to_list(counts)} end)}
      end
    end
  end

  defp split_summary_args(filters_or_opts, []) when is_list(filters_or_opts) do
    if Keyword.keyword?(filters_or_opts) and
         Enum.any?(filters_or_opts, fn {k, _} ->
           k in [:repo, :telemetry_backend, :warehouse_query, :now]
         end) do
      {%{}, filters_or_opts}
    else
      {filters_or_opts, []}
    end
  end

  defp split_summary_args(filters, opts), do: {filters || %{}, opts}

  defp build_bfd_filter_where(filters, start_idx \\ 1) do
    {clauses, params, _next_idx} =
      {[], [], start_idx}
      |> maybe_add_sql_filter(
        "s.device_uid = $",
        Helpers.blank_to_nil(Helpers.get_param(filters, :device_uid))
      )
      |> maybe_add_sql_filter(
        "s.state = $",
        Helpers.blank_to_nil(Helpers.get_param(filters, :state))
      )
      |> maybe_add_sql_filter(
        "s.is_flapping = $",
        Helpers.parse_optional_bool(Helpers.get_param(filters, :flapping))
      )

    if clauses == [] do
      {"", []}
    else
      {"WHERE " <> Enum.join(clauses, " AND "), params}
    end
  end

  defp maybe_add_sql_filter(acc, _prefix, nil), do: acc

  defp maybe_add_sql_filter({clauses, params, next_idx}, prefix, value) do
    {clauses ++ ["#{prefix}#{next_idx}"], params ++ [value], next_idx + 1}
  end

  defp fetch_bfd_period_telemetry(filters, opts) do
    {_where_sql, filter_params} = build_bfd_filter_where(filters)

    case {filter_params == [], Helpers.active_telemetry_backend(opts)} do
      {true, :starrocks} ->
        fetch_starrocks_bfd_periods(opts)

      {true, :cnpg} ->
        fetch_cnpg_bfd_periods(opts)

      {false, :cnpg} ->
        fetch_cnpg_filtered_bfd_periods(filters, opts)

      {false, :starrocks} ->
        fetch_starrocks_filtered_bfd_periods(filters, opts)
    end
  end

  defp period_row_to_list([u1, d1, f1, u24, d24, f24, u7, d7, f7]) do
    {:ok,
     [
       %{
         period: "1h",
         up: Helpers.to_count(u1),
         down: Helpers.to_count(d1),
         flaps: Helpers.to_count(f1)
       },
       %{
         period: "24h",
         up: Helpers.to_count(u24),
         down: Helpers.to_count(d24),
         flaps: Helpers.to_count(f24)
       },
       %{
         period: "7d",
         up: Helpers.to_count(u7),
         down: Helpers.to_count(d7),
         flaps: Helpers.to_count(f7)
       }
     ]}
  end

  defp period_row_to_list(other), do: {:error, {:invalid_bfd_period_row, other}}

  defp cnpg_period_select_sql(alias_prefix) do
    p = if alias_prefix == "", do: "", else: alias_prefix <> "."

    """
    COUNT(*) FILTER (WHERE #{p}"timestamp" >= now() - interval '1 hour' AND #{p}value >= 1)::bigint AS up_1h,
    COUNT(*) FILTER (WHERE #{p}"timestamp" >= now() - interval '1 hour' AND #{p}value < 1)::bigint AS down_1h,
    COUNT(*) FILTER (
      WHERE #{p}"timestamp" >= now() - interval '1 hour'
        AND #{p}metric_name = 'routing.bfd.session_up'
        AND #{p}tags->>'transitioned' = 'true'
    )::bigint AS flaps_1h,
    COUNT(*) FILTER (WHERE #{p}"timestamp" >= now() - interval '24 hours' AND #{p}value >= 1)::bigint AS up_24h,
    COUNT(*) FILTER (WHERE #{p}"timestamp" >= now() - interval '24 hours' AND #{p}value < 1)::bigint AS down_24h,
    COUNT(*) FILTER (
      WHERE #{p}"timestamp" >= now() - interval '24 hours'
        AND #{p}metric_name = 'routing.bfd.session_up'
        AND #{p}tags->>'transitioned' = 'true'
    )::bigint AS flaps_24h,
    COUNT(*) FILTER (WHERE #{p}value >= 1)::bigint AS up_7d,
    COUNT(*) FILTER (WHERE #{p}value < 1)::bigint AS down_7d,
    COUNT(*) FILTER (
      WHERE #{p}metric_name = 'routing.bfd.session_up'
        AND #{p}tags->>'transitioned' = 'true'
    )::bigint AS flaps_7d
    """
  end

  defp starrocks_period_select_sql do
    "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -1 HOUR) AND value >= 1 THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -1 HOUR) AND value < 1 THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -1 HOUR) AND metric_name = 'routing.bfd.session_up' AND get_json_string(tags, '$.transitioned') = 'true' THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) AND value >= 1 THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) AND value < 1 THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) AND metric_name = 'routing.bfd.session_up' AND get_json_string(tags, '$.transitioned') = 'true' THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN value >= 1 THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN value < 1 THEN 1 ELSE 0 END), 0), " <>
      "COALESCE(SUM(CASE WHEN metric_name = 'routing.bfd.session_up' AND get_json_string(tags, '$.transitioned') = 'true' THEN 1 ELSE 0 END), 0)"
  end

  defp fetch_cnpg_bfd_periods(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    sql = """
    SELECT #{cnpg_period_select_sql("")}
    FROM platform.timeseries_metrics
    WHERE metric_name = 'routing.bfd.session_up'
      AND "timestamp" >= now() - interval '7 days'
    """

    parse_period_query_result(Helpers.safe_query(repo, sql, []))
  end

  defp fetch_cnpg_filtered_bfd_periods(filters, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {where_sql, params} = build_bfd_filter_where(filters, 2)
    sub_filter = String.replace_prefix(where_sql, "WHERE ", "AND ")

    sql = """
    SELECT #{cnpg_period_select_sql("m")}
    FROM platform.timeseries_metrics m
    WHERE m.metric_name = 'routing.bfd.session_up'
      AND m."timestamp" >= now() - interval '7 days'
      AND EXISTS (
        SELECT 1
        FROM #{BfdFlapTracker.live_sessions_from_sql("$1")}
        WHERE s.device_uid = m.device_id
          AND COALESCE(NULLIF(m.tags->>'vrf', ''), 'default') = s.vrf
          AND COALESCE(NULLIF(m.tags->>'local_ip', ''), '') = s.local_ip
          AND COALESCE(NULLIF(m.tags->>'remote_ip', ''), m.target_device_ip, '') = s.remote_ip
          AND COALESCE(NULLIF(m.tags->>'interface_name', ''), NULLIF(m.tags->>'interface', ''), '') = s.interface_name
          #{sub_filter}
      )
    """

    parse_period_query_result(Helpers.safe_query(repo, sql, [now | params]))
  end

  defp fetch_starrocks_filtered_bfd_periods(filters, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    {where_sql, params} = build_bfd_filter_where(filters, 2)

    sql = """
    SELECT s.device_uid, s.vrf, s.local_ip, s.remote_ip, s.interface_name
    FROM #{BfdFlapTracker.live_sessions_from_sql("$1")}
    #{where_sql}
    """

    case Helpers.safe_query(repo, sql, [now | params]) do
      {:ok, %{rows: rows}} ->
        sessions =
          Enum.map(rows, fn [dev, vrf, local_ip, remote_ip, if_name] ->
            %{
              device_uid: dev,
              vrf: vrf,
              local_ip: local_ip,
              remote_ip: remote_ip,
              interface_name: if_name
            }
          end)

        if sessions == [] do
          {:ok, empty_bfd_periods()}
        else
          with {:ok, timelines} <- bfd_session_timelines(sessions, opts) do
            periods =
              timelines
              |> Map.values()
              |> Enum.reduce(zero_period_counts(), fn periods, acc ->
                Enum.reduce(periods, acc, fn %{period: p, up: u, down: d, flaps: f}, inner ->
                  Map.update!(inner, p, fn cur ->
                    %{up: cur.up + u, down: cur.down + d, flaps: cur.flaps + f}
                  end)
                end)
              end)
              |> period_counts_to_list()

            {:ok, periods}
          end
        end

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:unexpected_query_result, other}}
    end
  end

  defp fetch_starrocks_bfd_periods(opts) do
    table = StarRocksEnv.table("timeseries_metrics")

    sql =
      "SELECT #{starrocks_period_select_sql()} " <>
        "FROM #{table} " <>
        "WHERE metric_name = 'routing.bfd.session_up' " <>
        "AND `timestamp` >= DATE_ADD(NOW(), INTERVAL -7 DAY)"

    query_fn = Keyword.get(opts, :warehouse_query, &StarRocksQuery.execute/1)
    parse_period_query_result(safe_warehouse_query(query_fn, sql))
  end

  defp parse_period_query_result({:ok, %{rows: [row]}}), do: period_row_to_list(row)
  defp parse_period_query_result({:ok, %{rows: []}}), do: {:ok, empty_bfd_periods()}
  defp parse_period_query_result({:error, reason}), do: {:error, reason}
  defp parse_period_query_result(other), do: {:error, {:unexpected_query_result, other}}

  defp safe_warehouse_query(query_fn, sql) do
    query_fn.(sql)
  rescue
    _ -> {:error, :warehouse_query_failed}
  end

  defp fetch_bfd_session_timeline_rows(device_uids, opts) do
    case Helpers.active_telemetry_backend(opts) do
      :starrocks -> fetch_starrocks_bfd_session_timeline_rows(device_uids, opts)
      :cnpg -> fetch_cnpg_bfd_session_timeline_rows(device_uids, opts)
    end
  end

  defp fetch_cnpg_bfd_session_timeline_rows(device_uids, opts) do
    repo = Keyword.get(opts, :repo, Repo)

    sql = """
    SELECT
      device_id,
      COALESCE(NULLIF(tags->>'vrf', ''), 'default') AS vrf,
      COALESCE(NULLIF(tags->>'local_ip', ''), '') AS local_ip,
      COALESCE(NULLIF(tags->>'remote_ip', ''), target_device_ip, '') AS remote_ip,
      COALESCE(NULLIF(tags->>'interface_name', ''), NULLIF(tags->>'interface', ''), '') AS interface_name,
      #{cnpg_period_select_sql("")}
    FROM platform.timeseries_metrics
    WHERE metric_name = 'routing.bfd.session_up'
      AND device_id = ANY($1)
      AND "timestamp" >= now() - interval '7 days'
    GROUP BY 1, 2, 3, 4, 5
    """

    case Helpers.safe_query(repo, sql, [device_uids]) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_query_result, other}}
    end
  end

  defp fetch_starrocks_bfd_session_timeline_rows(device_uids, opts) do
    quoted = Enum.flat_map(device_uids, &Helpers.quote_id/1)

    if quoted == [] do
      {:ok, []}
    else
      table = StarRocksEnv.table("timeseries_metrics")
      in_list = Enum.join(quoted, ", ")

      sql =
        "SELECT device_id, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.vrf'), ''), 'default'), " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.local_ip'), ''), ''), " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.remote_ip'), ''), target_device_ip, ''), " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.interface_name'), ''), NULLIF(get_json_string(tags, '$.interface'), ''), ''), " <>
          "#{starrocks_period_select_sql()} " <>
          "FROM #{table} " <>
          "WHERE metric_name = 'routing.bfd.session_up' " <>
          "AND device_id IN (#{in_list}) " <>
          "AND `timestamp` >= DATE_ADD(NOW(), INTERVAL -7 DAY) " <>
          "GROUP BY 1, 2, 3, 4, 5"

      query_fn = Keyword.get(opts, :warehouse_query, &StarRocksQuery.execute/1)

      case safe_warehouse_query(query_fn, sql) do
        {:ok, %{rows: rows}} -> {:ok, rows}
        {:error, reason} -> {:error, reason}
        other -> {:error, {:unexpected_query_result, other}}
      end
    end
  end

  defp zero_period_counts do
    %{
      "1h" => %{up: 0, down: 0, flaps: 0},
      "24h" => %{up: 0, down: 0, flaps: 0},
      "7d" => %{up: 0, down: 0, flaps: 0}
    }
  end

  defp add_period_counts(acc, [u1, d1, f1, u24, d24, f24, u7, d7, f7]) do
    %{
      "1h" => %{
        up: acc["1h"].up + Helpers.to_count(u1),
        down: acc["1h"].down + Helpers.to_count(d1),
        flaps: acc["1h"].flaps + Helpers.to_count(f1)
      },
      "24h" => %{
        up: acc["24h"].up + Helpers.to_count(u24),
        down: acc["24h"].down + Helpers.to_count(d24),
        flaps: acc["24h"].flaps + Helpers.to_count(f24)
      },
      "7d" => %{
        up: acc["7d"].up + Helpers.to_count(u7),
        down: acc["7d"].down + Helpers.to_count(d7),
        flaps: acc["7d"].flaps + Helpers.to_count(f7)
      }
    }
  end

  defp add_period_counts(acc, _), do: acc

  defp period_counts_to_list(counts) do
    for period <- ["1h", "24h", "7d"] do
      c = Map.fetch!(counts, period)
      %{period: period, up: c.up, down: c.down, flaps: c.flaps}
    end
  end
end
