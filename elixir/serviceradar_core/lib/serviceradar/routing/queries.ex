defmodule ServiceRadar.Routing.Queries do
  @moduledoc """
  Shared read/query service for routing control-plane entities.

  Used by both authenticated HTTP/JSON controllers and LiveViews so filtering,
  pagination bounds, and summary calculations stay in one domain owner.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Analytics.StarRocks.Env, as: StarRocksEnv
  alias ServiceRadar.Analytics.StarRocks.Query, as: StarRocksQuery
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BfdSession
  alias ServiceRadar.Routing.BgpPeer
  alias ServiceRadar.Routing.IgpAdjacency
  alias ServiceRadar.Routing.L2vpnService

  @default_limit 100
  @max_limit 1_000

  @spec list_bgp_peers(keyword() | map(), keyword()) :: [map()]
  def list_bgp_peers(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(p in BgpPeer,
        order_by: [asc: p.device_uid, asc: p.vrf, asc: p.peer_ip, asc: p.id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:vrf, get_param(filters, :vrf))
      |> maybe_eq(:state, get_param(filters, :state))
      |> maybe_eq(:source, get_param(filters, :source))
      |> maybe_int_eq(:remote_asn, get_param(filters, :remote_asn))

    query
    |> repo.all()
    |> Enum.map(&bgp_to_map/1)
    |> enrich_bgp_peers_with_gnmi_metrics(opts)
  end

  @spec list_igp_adjacencies(keyword() | map(), keyword()) :: [map()]
  def list_igp_adjacencies(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(a in IgpAdjacency,
        order_by: [
          asc: a.device_uid,
          asc: a.protocol,
          asc: a.level_or_area,
          asc: a.interface_name,
          asc: a.neighbor_id,
          asc: a.id
        ],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:protocol, get_param(filters, :protocol))
      |> maybe_eq(:state, get_param(filters, :state))

    query |> repo.all() |> Enum.map(&igp_to_map/1)
  end

  @spec list_bfd_sessions(keyword() | map(), keyword()) :: [map()]
  def list_bfd_sessions(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(s in BfdSession,
        order_by: [
          desc: s.is_flapping,
          desc: s.flaps_1h,
          asc: s.device_uid,
          asc: s.vrf,
          asc: s.remote_ip,
          asc: s.interface_name,
          asc: s.id
        ],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:state, get_param(filters, :state))
      |> maybe_bool_eq(
        :is_flapping,
        get_param(filters, :flapping) || get_param(filters, :is_flapping)
      )

    query |> repo.all() |> Enum.map(&bfd_to_map/1)
  end

  @spec list_l2vpn_services(keyword() | map(), keyword()) :: [map()]
  def list_l2vpn_services(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = clamp_limit(get_param(filters, :limit))
    offset = clamp_offset(get_param(filters, :offset))

    query =
      from(s in L2vpnService,
        order_by: [asc: s.device_uid, asc: s.service_type, asc: s.service_name, asc: s.id],
        limit: ^limit,
        offset: ^offset
      )
      |> maybe_eq(:device_uid, get_param(filters, :device_uid))
      |> maybe_eq(:service_type, get_param(filters, :service_type))
      |> maybe_eq(:oper_state, get_param(filters, :oper_state))

    query |> repo.all() |> Enum.map(&l2vpn_to_map/1)
  end

  @doc """
  Computes BFD device/OS health breakdowns and multi-period state counts (`1h`,
  `24h`, `7d`) for the BFD Session Monitor UI and API.
  """
  @spec bfd_health_summary(keyword()) :: map()
  def bfd_health_summary(opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    sql = """
    SELECT
      COALESCE(NULLIF(d.os->>'name', ''), NULLIF(d.vendor_name, ''), 'Unknown OS') AS os_name,
      COUNT(*)::bigint AS total,
      COUNT(*) FILTER (WHERE lower(s.state) = 'up')::bigint AS up_count,
      COUNT(*) FILTER (WHERE lower(s.state) <> 'up')::bigint AS down_count,
      COUNT(*) FILTER (WHERE s.is_flapping)::bigint AS flapping_count,
      COALESCE(SUM(s.flaps_1h), 0)::bigint AS flaps_1h,
      COALESCE(SUM(s.flaps_24h), 0)::bigint AS flaps_24h
    FROM platform.routing_bfd_sessions s
    LEFT JOIN platform.ocsf_devices d ON d.uid = s.device_uid
    GROUP BY 1
    ORDER BY flapping_count DESC, down_count DESC, total DESC
    """

    by_os =
      case repo.query(sql, []) do
        {:ok, %{rows: rows}} ->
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

        _ ->
          []
      end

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

    periods = fetch_bfd_period_telemetry(opts)

    %{totals: totals, by_os: by_os, periods: periods}
  end

  defp fetch_bfd_period_telemetry(opts) do
    row =
      case active_telemetry_backend(opts) do
        :starrocks -> fetch_starrocks_bfd_period_row(opts)
        :cnpg -> fetch_cnpg_bfd_period_row(opts)
      end

    case row do
      [up_1h, down_1h, flaps_1h, up_24h, down_24h, flaps_24h, up_7d, down_7d, flaps_7d] ->
        [
          %{
            period: "1h",
            up: to_count(up_1h),
            down: to_count(down_1h),
            flaps: to_count(flaps_1h)
          },
          %{
            period: "24h",
            up: to_count(up_24h),
            down: to_count(down_24h),
            flaps: to_count(flaps_24h)
          },
          %{period: "7d", up: to_count(up_7d), down: to_count(down_7d), flaps: to_count(flaps_7d)}
        ]

      _ ->
        [
          %{period: "1h", up: 0, down: 0, flaps: 0},
          %{period: "24h", up: 0, down: 0, flaps: 0},
          %{period: "7d", up: 0, down: 0, flaps: 0}
        ]
    end
  end

  defp fetch_cnpg_bfd_period_row(opts) do
    repo = Keyword.get(opts, :repo, Repo)

    sql = """
    SELECT
      COUNT(*) FILTER (WHERE "timestamp" >= now() - interval '1 hour' AND value >= 1)::bigint AS up_1h,
      COUNT(*) FILTER (WHERE "timestamp" >= now() - interval '1 hour' AND value < 1)::bigint AS down_1h,
      COUNT(*) FILTER (
        WHERE "timestamp" >= now() - interval '1 hour'
          AND metric_name = 'routing.bfd.session_up'
          AND tags->>'transitioned' = 'true'
      )::bigint AS flaps_1h,
      COUNT(*) FILTER (WHERE "timestamp" >= now() - interval '24 hours' AND value >= 1)::bigint AS up_24h,
      COUNT(*) FILTER (WHERE "timestamp" >= now() - interval '24 hours' AND value < 1)::bigint AS down_24h,
      COUNT(*) FILTER (
        WHERE "timestamp" >= now() - interval '24 hours'
          AND metric_name = 'routing.bfd.session_up'
          AND tags->>'transitioned' = 'true'
      )::bigint AS flaps_24h,
      COUNT(*) FILTER (WHERE value >= 1)::bigint AS up_7d,
      COUNT(*) FILTER (WHERE value < 1)::bigint AS down_7d,
      COUNT(*) FILTER (
        WHERE metric_name = 'routing.bfd.session_up'
          AND tags->>'transitioned' = 'true'
      )::bigint AS flaps_7d
    FROM platform.timeseries_metrics
    WHERE metric_name IN ('routing.bfd.session_up', 'gnmi.routing.bfd.session_up')
      AND "timestamp" >= now() - interval '7 days'
    """

    case safe_query(repo, sql, []) do
      {:ok, %{rows: [row]}} -> row
      _ -> nil
    end
  end

  defp fetch_starrocks_bfd_period_row(opts) do
    table = StarRocksEnv.table("timeseries_metrics")

    sql =
      "SELECT " <>
        "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -1 HOUR) AND value >= 1 THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -1 HOUR) AND value < 1 THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -1 HOUR) AND metric_name = 'routing.bfd.session_up' AND get_json_string(tags, '$.transitioned') = 'true' THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) AND value >= 1 THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) AND value < 1 THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) AND metric_name = 'routing.bfd.session_up' AND get_json_string(tags, '$.transitioned') = 'true' THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN value >= 1 THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN value < 1 THEN 1 ELSE 0 END), 0), " <>
        "COALESCE(SUM(CASE WHEN metric_name = 'routing.bfd.session_up' AND get_json_string(tags, '$.transitioned') = 'true' THEN 1 ELSE 0 END), 0) " <>
        "FROM #{table} " <>
        "WHERE metric_name IN ('routing.bfd.session_up', 'gnmi.routing.bfd.session_up') " <>
        "AND `timestamp` >= DATE_ADD(NOW(), INTERVAL -7 DAY)"

    query_fn = Keyword.get(opts, :warehouse_query, &StarRocksQuery.execute/1)

    case query_fn.(sql) do
      {:ok, %{rows: [row]}} -> row
      _ -> nil
    end
  end

  defp to_count(v) when is_integer(v) and v >= 0, do: v
  defp to_count(v) when is_float(v) and v >= 0.0, do: trunc(v)

  defp to_count(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  defp to_count(_), do: 0

  @doc """
  Returns recent BGP update series points keyed by `{device_uid, vrf, peer_ip}`
  for sparkline rendering, reading both `routing.bgp.updates_*` and
  `gnmi.routing.bgp.updates_*` from the active telemetry backend.
  """
  @spec bgp_update_sparklines([map()], keyword()) ::
          %{{String.t(), String.t(), String.t()} => [number()]}
  def bgp_update_sparklines(peers, opts \\ []) when is_list(peers) do
    device_uids = peers |> Enum.map(& &1.device_uid) |> Enum.uniq()

    if device_uids == [] do
      %{}
    else
      rows = fetch_bgp_sparkline_rows(device_uids, opts)

      rows
      |> Enum.group_by(
        fn [dev, vrf, peer, _val] -> {dev, normalize_vrf(vrf), peer} end,
        fn [_dev, _vrf, _peer, val] -> val || 0.0 end
      )
      |> Map.new(fn {k, vals} -> {k, Enum.take(vals, -12)} end)
    end
  end

  defp fetch_bgp_sparkline_rows(device_uids, opts) do
    case active_telemetry_backend(opts) do
      :starrocks ->
        fetch_starrocks_sparkline_rows(device_uids, opts)

      :cnpg ->
        repo = Keyword.get(opts, :repo, Repo)

        sql = """
        SELECT
          device_id,
          COALESCE(NULLIF(tags->>'vrf', ''), NULLIF(tags->>'network_instance', ''), 'default') AS vrf,
          COALESCE(NULLIF(tags->>'peer_ip', ''), NULLIF(tags->>'neighbor', ''), target_device_ip, '') AS peer_ip,
          value
        FROM platform.timeseries_metrics
        WHERE metric_name IN (
          'routing.bgp.updates_in',
          'routing.bgp.updates_out',
          'gnmi.routing.bgp.updates_received',
          'gnmi.routing.bgp.updates_sent'
        )
          AND device_id = ANY($1)
          AND "timestamp" >= now() - interval '24 hours'
        ORDER BY "timestamp" ASC
        LIMIT 2000
        """

        case safe_query(repo, sql, [device_uids]) do
          {:ok, %{rows: rows}} -> rows
          _ -> []
        end
    end
  end

  defp fetch_starrocks_sparkline_rows(device_uids, opts) do
    quoted = Enum.flat_map(device_uids, &quote_id/1)

    if quoted == [] do
      []
    else
      table = StarRocksEnv.table("timeseries_metrics")
      in_list = Enum.join(quoted, ", ")

      sql =
        "SELECT device_id, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.vrf'), ''), NULLIF(get_json_string(tags, '$.network_instance'), ''), 'default') AS vrf, " <>
          "COALESCE(NULLIF(get_json_string(tags, '$.peer_ip'), ''), NULLIF(get_json_string(tags, '$.neighbor'), ''), target_device_ip, '') AS peer_ip, " <>
          "value " <>
          "FROM #{table} " <>
          "WHERE metric_name IN ('routing.bgp.updates_in', 'routing.bgp.updates_out', 'gnmi.routing.bgp.updates_received', 'gnmi.routing.bgp.updates_sent') " <>
          "AND device_id IN (#{in_list}) " <>
          "AND `timestamp` >= DATE_ADD(NOW(), INTERVAL -24 HOUR) " <>
          "ORDER BY `timestamp` ASC LIMIT 2000"

      query_fn = Keyword.get(opts, :warehouse_query, &StarRocksQuery.execute/1)

      case query_fn.(sql) do
        {:ok, %{rows: rows}} when is_list(rows) -> rows
        _ -> []
      end
    end
  end

  defp enrich_bgp_peers_with_gnmi_metrics([], _opts), do: []

  defp enrich_bgp_peers_with_gnmi_metrics(peers, opts) do
    device_uids = peers |> Enum.map(& &1.device_uid) |> Enum.uniq()
    rows = fetch_latest_gnmi_bgp_metric_rows(device_uids, opts)

    if rows == [] do
      peers
    else
      by_peer = aggregate_gnmi_bgp_metrics(rows)

      Enum.map(peers, fn peer ->
        case Map.get(by_peer, {peer.device_uid, normalize_vrf(peer.vrf), peer.peer_ip}) do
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

  defp fetch_latest_gnmi_bgp_metric_rows(device_uids, opts) do
    case active_telemetry_backend(opts) do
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

        case safe_query(repo, sql, [device_uids]) do
          {:ok, %{rows: rows}} -> rows
          _ -> []
        end
    end
  end

  defp fetch_starrocks_gnmi_bgp_metric_rows(device_uids, opts) do
    quoted = Enum.flat_map(device_uids, &quote_id/1)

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
        key = {dev, normalize_vrf(vrf), peer_ip}

        entry =
          Map.get(acc, key, %{
            address_families: %{},
            prefixes_received: nil,
            prefixes_advertised: nil,
            updates_in: nil,
            updates_out: nil
          })

        updated = apply_gnmi_bgp_metric(entry, metric_name, afi_safi, int_val)
        Map.put(acc, key, updated)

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

  defp normalize_vrf(nil), do: "default"
  defp normalize_vrf(""), do: "default"
  defp normalize_vrf(vrf), do: to_string(vrf)

  defp active_telemetry_backend(opts) do
    Keyword.get_lazy(opts, :telemetry_backend, fn ->
      if Destination.enabled?(), do: :starrocks, else: :cnpg
    end)
  end

  defp safe_query(repo, sql, params) do
    repo.query(sql, params)
  rescue
    _ -> {:error, :query_failed}
  end

  defp quote_id(value) when is_binary(value) do
    if value =~ ~r/^[A-Za-z0-9:_.\/-]+$/, do: ["'#{value}'"], else: []
  end

  defp quote_id(_), do: []

  @doc "Computes MAC FDB utilization percentage (0.0..100.0) or nil if unlimited."
  @spec mac_fdb_utilization_pct(non_neg_integer(), pos_integer() | nil) :: float() | nil
  def mac_fdb_utilization_pct(_count, nil), do: nil
  def mac_fdb_utilization_pct(_count, limit) when limit <= 0, do: nil

  def mac_fdb_utilization_pct(count, limit) when is_integer(count) and is_integer(limit) do
    Float.round(min(count / limit * 100.0, 100.0), 1)
  end

  defp bgp_to_map(p) do
    %{
      id: p.id,
      device_uid: p.device_uid,
      vrf: p.vrf,
      peer_ip: p.peer_ip,
      local_ip: p.local_ip,
      local_asn: p.local_asn,
      remote_asn: p.remote_asn,
      remote_bgp_id: p.remote_bgp_id,
      state: p.state,
      admin_status: p.admin_status,
      source: p.source,
      address_families: p.address_families || %{},
      prefixes_received: p.prefixes_received,
      prefixes_accepted: p.prefixes_accepted,
      prefixes_advertised: p.prefixes_advertised,
      updates_in: p.updates_in,
      updates_out: p.updates_out,
      uptime_seconds: p.uptime_seconds,
      last_error: p.last_error,
      last_transition_at: p.last_transition_at,
      observed_at: p.observed_at,
      metadata: p.metadata || %{}
    }
  end

  defp igp_to_map(a) do
    %{
      id: a.id,
      device_uid: a.device_uid,
      protocol: a.protocol,
      level_or_area: a.level_or_area,
      interface_name: a.interface_name,
      neighbor_id: a.neighbor_id,
      neighbor_ip: a.neighbor_ip,
      neighbor_system_name: a.neighbor_system_name,
      state: a.state,
      uptime_seconds: a.uptime_seconds,
      metric: a.metric,
      source: a.source,
      last_transition_at: a.last_transition_at,
      observed_at: a.observed_at,
      metadata: a.metadata || %{}
    }
  end

  defp bfd_to_map(s) do
    %{
      id: s.id,
      device_uid: s.device_uid,
      vrf: s.vrf,
      local_ip: s.local_ip,
      remote_ip: s.remote_ip,
      interface_name: s.interface_name,
      local_disc: s.local_disc,
      remote_disc: s.remote_disc,
      state: s.state,
      diagnostic: s.diagnostic,
      min_tx_ms: s.min_tx_ms,
      min_rx_ms: s.min_rx_ms,
      detect_multiplier: s.detect_multiplier,
      flaps_1h: s.flaps_1h,
      flaps_24h: s.flaps_24h,
      is_flapping: s.is_flapping,
      source: s.source,
      last_transition_at: s.last_transition_at,
      observed_at: s.observed_at,
      metadata: s.metadata || %{}
    }
  end

  defp l2vpn_to_map(s) do
    %{
      id: s.id,
      device_uid: s.device_uid,
      service_type: s.service_type,
      service_name: s.service_name,
      service_id: s.service_id,
      vrf_rd: s.vrf_rd,
      oper_state: s.oper_state,
      admin_state: s.admin_state,
      pe_count: s.pe_count,
      attachment_circuits: s.attachment_circuits || [],
      mac_fdb_count: s.mac_fdb_count,
      mac_fdb_limit: s.mac_fdb_limit,
      mac_fdb_utilization_pct: mac_fdb_utilization_pct(s.mac_fdb_count, s.mac_fdb_limit),
      source: s.source,
      observed_at: s.observed_at,
      metadata: s.metadata || %{}
    }
  end

  defp maybe_eq(query, _field, nil), do: query
  defp maybe_eq(query, _field, ""), do: query
  defp maybe_eq(query, field, value), do: where(query, [r], field(r, ^field) == ^to_string(value))

  defp maybe_int_eq(query, _field, nil), do: query
  defp maybe_int_eq(query, _field, ""), do: query

  defp maybe_int_eq(query, field, value) when is_integer(value) do
    where(query, [r], field(r, ^field) == ^value)
  end

  defp maybe_int_eq(query, field, value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> where(query, [r], field(r, ^field) == ^int)
      _ -> query
    end
  end

  defp maybe_bool_eq(query, _field, nil), do: query
  defp maybe_bool_eq(query, _field, ""), do: query

  defp maybe_bool_eq(query, field, val) when val in [true, "true", "1"],
    do: where(query, [r], field(r, ^field) == true)

  defp maybe_bool_eq(query, field, val) when val in [false, "false", "0"],
    do: where(query, [r], field(r, ^field) == false)

  defp maybe_bool_eq(query, _field, _), do: query

  defp clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  defp clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {int, ""} when int > 0 -> min(int, @max_limit)
      _ -> @default_limit
    end
  end

  defp clamp_limit(_), do: @default_limit

  defp clamp_offset(offset) when is_integer(offset) and offset >= 0, do: offset

  defp clamp_offset(offset) when is_binary(offset) do
    case Integer.parse(String.trim(offset)) do
      {int, ""} when int >= 0 -> int
      _ -> 0
    end
  end

  defp clamp_offset(_), do: 0

  defp get_param(filters, key) when is_list(filters), do: Keyword.get(filters, key)

  defp get_param(filters, key) when is_map(filters),
    do: Map.get(filters, key) || Map.get(filters, Atom.to_string(key))
end
