defmodule ServiceRadar.Routing.Queries.BgpTelemetry do
  @moduledoc false

  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.Queries.Helpers

  @spec bgp_update_sparklines([map()], keyword()) ::
          %{{String.t(), String.t(), String.t()} => %{in: [number()], out: [number()]}}
  def bgp_update_sparklines(peers, opts \\ []) when is_list(peers) do
    device_uids = peers |> Enum.map(& &1.device_uid) |> Enum.uniq()

    if device_uids == [] do
      %{}
    else
      device_uids
      |> fetch_bgp_sparkline_rows(opts)
      |> Enum.reduce(%{}, fn
        [dev, vrf, peer, dir, source_family, val], acc when dir in ["in", "out"] ->
          key = {dev, Helpers.normalize_vrf(vrf), peer}
          dir_atom = if dir == "in", do: :in, else: :out
          src = normalize_sparkline_source(source_family)
          entry = Map.get(acc, key, %{in: %{}, out: %{}})

          updated_dir =
            Map.update(Map.fetch!(entry, dir_atom), src, [to_float(val)], &[to_float(val) | &1])

          Map.put(acc, key, Map.put(entry, dir_atom, updated_dir))

        _, acc ->
          acc
      end)
      |> Map.new(fn {k, %{in: in_by_src, out: out_by_src}} ->
        {k,
         %{
           in: select_source_deltas(in_by_src),
           out: select_source_deltas(out_by_src)
         }}
      end)
    end
  end

  defp normalize_sparkline_source("gnmi"), do: "gnmi"
  defp normalize_sparkline_source(_), do: "routing"

  defp select_source_deltas(by_source) when is_map(by_source) do
    preferred =
      ["gnmi", "routing"]
      |> Enum.find_value([], fn src ->
        case Map.get(by_source, src) do
          values when is_list(values) and length(values) >= 2 ->
            values |> Enum.reverse() |> cumulative_deltas() |> Enum.take(-12)

          _ ->
            nil
        end
      end)

    preferred
  end

  defp cumulative_deltas(values) when length(values) >= 2 do
    values
    |> Enum.zip(tl(values))
    |> Enum.map(fn {prev, curr} -> if curr >= prev, do: curr - prev, else: 0.0 end)
  end

  defp cumulative_deltas(_), do: []

  defp to_float(v) when is_integer(v), do: v * 1.0
  defp to_float(v) when is_float(v), do: v
  defp to_float(_), do: 0.0

  def enrich_bgp_peers_with_gnmi_metrics([], _opts), do: []

  def enrich_bgp_peers_with_gnmi_metrics(peers, opts) do
    device_uids = peers |> Enum.map(& &1.device_uid) |> Enum.uniq()
    rows = fetch_latest_gnmi_bgp_metric_rows(device_uids, opts)

    if rows == [] do
      peers
    else
      by_peer = aggregate_gnmi_bgp_metrics(rows)

      Enum.map(peers, fn peer ->
        case Map.get(by_peer, {peer.device_uid, Helpers.normalize_vrf(peer.vrf), peer.peer_ip}) do
          nil ->
            peer

          measured ->
            merged_af =
              if peer.address_families == %{} do
                measured.address_families
              else
                Map.merge(measured.address_families, peer.address_families)
              end

            %{
              peer
              | address_families: merged_af,
                prefixes_received:
                  pick_counter(peer.prefixes_received, measured.prefixes_received),
                prefixes_advertised:
                  pick_counter(peer.prefixes_advertised, measured.prefixes_advertised),
                updates_in: pick_counter(peer.updates_in, measured.updates_in),
                updates_out: pick_counter(peer.updates_out, measured.updates_out)
            }
        end
      end)
    end
  end

  defp fetch_bgp_sparkline_rows(device_uids, opts) do
    case Helpers.active_telemetry_backend(opts) do
      :starrocks ->
        fetch_starrocks_sparkline_rows(device_uids, opts)

      :cnpg ->
        repo = Keyword.get(opts, :repo, Repo)

        sql = """
        SELECT device_id, vrf, peer_ip, direction, source_family, value
        FROM (
          SELECT
            device_id,
            COALESCE(NULLIF(tags->>'vrf', ''), NULLIF(tags->>'network_instance', ''), 'default') AS vrf,
            COALESCE(NULLIF(tags->>'peer_ip', ''), NULLIF(tags->>'neighbor', ''), target_device_ip, '') AS peer_ip,
            CASE
              WHEN metric_name IN ('routing.bgp.updates_in', 'gnmi.routing.bgp.updates_received') THEN 'in'
              ELSE 'out'
            END AS direction,
            CASE
              WHEN metric_name LIKE 'gnmi.%' THEN 'gnmi'
              ELSE 'routing'
            END AS source_family,
            "timestamp",
            value,
            ROW_NUMBER() OVER (
              PARTITION BY
                device_id,
                COALESCE(NULLIF(tags->>'vrf', ''), NULLIF(tags->>'network_instance', ''), 'default'),
                COALESCE(NULLIF(tags->>'peer_ip', ''), NULLIF(tags->>'neighbor', ''), target_device_ip, ''),
                CASE
                  WHEN metric_name IN ('routing.bgp.updates_in', 'gnmi.routing.bgp.updates_received') THEN 'in'
                  ELSE 'out'
                END,
                CASE
                  WHEN metric_name LIKE 'gnmi.%' THEN 'gnmi'
                  ELSE 'routing'
                END
              ORDER BY "timestamp" DESC
            ) AS rn
          FROM platform.timeseries_metrics
          WHERE metric_name IN (
            'routing.bgp.updates_in',
            'routing.bgp.updates_out',
            'gnmi.routing.bgp.updates_received',
            'gnmi.routing.bgp.updates_sent'
          )
            AND device_id = ANY($1)
            AND "timestamp" >= now() - interval '24 hours'
        ) recent
        WHERE rn <= 13
        ORDER BY device_id ASC, vrf ASC, peer_ip ASC, direction ASC, source_family ASC, "timestamp" ASC
        """

        case Helpers.safe_query(repo, sql, [device_uids]) do
          {:ok, %{rows: rows}} -> rows
          _ -> []
        end
    end
  end

  defp fetch_starrocks_sparkline_rows(device_uids, opts) do
    quoted = Enum.flat_map(device_uids, &Helpers.quote_id/1)

    if quoted == [] do
      []
    else
      table = StarRocksEnv.table("timeseries_metrics")
      in_list = Enum.join(quoted, ", ")

      sql =
        "SELECT device_id, vrf, peer_ip, direction, source_family, value FROM (" <>
          "SELECT device_id, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.vrf'), ''), NULLIF(get_json_string(tags, '$.network_instance'), ''), 'default') AS vrf, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.peer_ip'), ''), NULLIF(get_json_string(tags, '$.neighbor'), ''), target_device_ip, '') AS peer_ip, " <>
          "CASE WHEN metric_name IN ('routing.bgp.updates_in', 'gnmi.routing.bgp.updates_received') THEN 'in' ELSE 'out' END AS direction, " <>
          "CASE WHEN metric_name LIKE 'gnmi.%' THEN 'gnmi' ELSE 'routing' END AS source_family, " <>
          "`timestamp`, value, " <>
          "ROW_NUMBER() OVER (" <>
          "PARTITION BY device_id, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.vrf'), ''), NULLIF(get_json_string(tags, '$.network_instance'), ''), 'default'), " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.peer_ip'), ''), NULLIF(get_json_string(tags, '$.neighbor'), ''), target_device_ip, ''), " <>
          "CASE WHEN metric_name IN ('routing.bgp.updates_in', 'gnmi.routing.bgp.updates_received') THEN 'in' ELSE 'out' END, " <>
          "CASE WHEN metric_name LIKE 'gnmi.%' THEN 'gnmi' ELSE 'routing' END " <>
          "ORDER BY `timestamp` DESC) AS rn " <>
          "FROM #{table} " <>
          "WHERE metric_name IN ('routing.bgp.updates_in', 'routing.bgp.updates_out', 'gnmi.routing.bgp.updates_received', 'gnmi.routing.bgp.updates_sent') " <>
          "AND device_id IN (#{in_list}) " <>
          "AND `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR)" <>
          ") recent WHERE rn <= 13 " <>
          "ORDER BY device_id ASC, vrf ASC, peer_ip ASC, direction ASC, source_family ASC, `timestamp` ASC"

      query_fn = Keyword.get(opts, :warehouse_query, &StarRocksQuery.execute/1)

      case query_fn.(sql) do
        {:ok, %{rows: rows}} when is_list(rows) -> rows
        _ -> []
      end
    end
  end

  defp fetch_latest_gnmi_bgp_metric_rows(device_uids, opts) do
    case Helpers.active_telemetry_backend(opts) do
      :starrocks ->
        fetch_starrocks_gnmi_bgp_metric_rows(device_uids, opts)

      :cnpg ->
        repo = Keyword.get(opts, :repo, Repo)

        sql = """
        SELECT DISTINCT ON (
          device_id,
          COALESCE(NULLIF(tags->>'network_instance', ''), NULLIF(tags->>'vrf', ''), 'default'),
          COALESCE(NULLIF(tags->>'neighbor', ''), NULLIF(tags->>'peer_ip', ''), ''),
          COALESCE(NULLIF(tags->>'afi_safi', ''), ''),
          metric_name
        )
          device_id,
          COALESCE(NULLIF(tags->>'network_instance', ''), NULLIF(tags->>'vrf', ''), 'default') AS vrf,
          COALESCE(NULLIF(tags->>'neighbor', ''), NULLIF(tags->>'peer_ip', ''), '') AS peer_ip,
          COALESCE(NULLIF(tags->>'afi_safi', ''), '') AS afi_safi,
          metric_name,
          value
        FROM platform.timeseries_metrics
        WHERE metric_name IN (
          'gnmi.routing.bgp.prefixes_received',
          'gnmi.routing.bgp.prefixes_sent',
          'gnmi.routing.bgp.updates_received',
          'gnmi.routing.bgp.updates_sent'
        )
          AND device_id = ANY($1)
          AND "timestamp" >= now() - interval '24 hours'
        ORDER BY
          device_id,
          COALESCE(NULLIF(tags->>'network_instance', ''), NULLIF(tags->>'vrf', ''), 'default'),
          COALESCE(NULLIF(tags->>'neighbor', ''), NULLIF(tags->>'peer_ip', ''), ''),
          COALESCE(NULLIF(tags->>'afi_safi', ''), ''),
          metric_name,
          "timestamp" DESC
        """

        case Helpers.safe_query(repo, sql, [device_uids]) do
          {:ok, %{rows: rows}} -> rows
          _ -> []
        end
    end
  end

  defp fetch_starrocks_gnmi_bgp_metric_rows(device_uids, opts) do
    quoted = Enum.flat_map(device_uids, &Helpers.quote_id/1)

    if quoted == [] do
      []
    else
      table = StarRocksEnv.table("timeseries_metrics")
      in_list = Enum.join(quoted, ", ")

      sql =
        "SELECT device_id, vrf, peer_ip, afi_safi, metric_name, value FROM (" <>
          "SELECT device_id, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.network_instance'), ''), NULLIF(get_json_string(tags, '$.vrf'), ''), 'default') AS vrf, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.neighbor'), ''), NULLIF(get_json_string(tags, '$.peer_ip'), ''), '') AS peer_ip, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.afi_safi'), ''), '') AS afi_safi, " <>
          "metric_name, value, " <>
          "ROW_NUMBER() OVER (" <>
          "PARTITION BY device_id, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.network_instance'), ''), NULLIF(get_json_string(tags, '$.vrf'), ''), 'default'), " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.neighbor'), ''), NULLIF(get_json_string(tags, '$.peer_ip'), ''), ''), " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.afi_safi'), ''), ''), metric_name " <>
          "ORDER BY `timestamp` DESC) AS rn " <>
          "FROM #{table} " <>
          "WHERE metric_name IN ('gnmi.routing.bgp.prefixes_received', 'gnmi.routing.bgp.prefixes_sent', 'gnmi.routing.bgp.updates_received', 'gnmi.routing.bgp.updates_sent') " <>
          "AND device_id IN (#{in_list}) " <>
          "AND `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR)" <>
          ") latest WHERE rn = 1"

      query_fn = Keyword.get(opts, :warehouse_query, &StarRocksQuery.execute/1)

      case query_fn.(sql) do
        {:ok, %{rows: rows}} when is_list(rows) -> rows
        _ -> []
      end
    end
  end

  defp aggregate_gnmi_bgp_metrics(rows) do
    Enum.reduce(rows, %{}, fn
      [dev, vrf, peer_ip, afi_safi, metric_name, val], acc
      when is_binary(dev) and is_binary(peer_ip) and peer_ip != "" ->
        int_val = trunc_non_neg(val)
        key = {dev, Helpers.normalize_vrf(vrf), peer_ip}

        entry =
          Map.get(acc, key, %{
            address_families: %{},
            prefixes_received: nil,
            prefixes_advertised: nil,
            updates_in: nil,
            updates_out: nil
          })

        Map.put(acc, key, apply_gnmi_bgp_metric(entry, metric_name, afi_safi, int_val))

      _, acc ->
        acc
    end)
  end

  defp apply_gnmi_bgp_metric(entry, _metric, _afi, nil), do: entry

  defp apply_gnmi_bgp_metric(entry, "gnmi.routing.bgp.prefixes_received", afi, val) do
    af = put_afi_counter(entry.address_families, afi, "received", val)
    %{entry | address_families: af, prefixes_received: (entry.prefixes_received || 0) + val}
  end

  defp apply_gnmi_bgp_metric(entry, "gnmi.routing.bgp.prefixes_sent", afi, val) do
    af = put_afi_counter(entry.address_families, afi, "sent", val)
    %{entry | address_families: af, prefixes_advertised: (entry.prefixes_advertised || 0) + val}
  end

  defp apply_gnmi_bgp_metric(entry, "gnmi.routing.bgp.updates_received", _afi, val) do
    %{entry | updates_in: val}
  end

  defp apply_gnmi_bgp_metric(entry, "gnmi.routing.bgp.updates_sent", _afi, val) do
    %{entry | updates_out: val}
  end

  defp apply_gnmi_bgp_metric(entry, _metric, _afi, _val), do: entry

  defp put_afi_counter(map, afi, field, val) when is_binary(afi) and afi != "" do
    existing = Map.get(map, afi, %{})
    Map.put(map, afi, Map.put(existing, field, val))
  end

  defp put_afi_counter(map, _afi, _field, _val), do: map

  defp pick_counter(current, nil), do: current
  defp pick_counter(0, measured) when is_integer(measured), do: measured
  defp pick_counter(nil, measured) when is_integer(measured), do: measured
  defp pick_counter(current, _measured), do: current

  defp trunc_non_neg(v) when is_integer(v) and v >= 0, do: v
  defp trunc_non_neg(v) when is_float(v) and v >= 0.0, do: trunc(v)
  defp trunc_non_neg(_), do: nil
end
