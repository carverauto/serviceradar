defmodule ServiceRadar.Routing.Queries do
  @moduledoc """
  Shared read/query service for routing control-plane entities.

  Used by both authenticated HTTP/JSON controllers and LiveViews so filtering,
  pagination bounds, and summary calculations stay in one domain owner.
  """

  import Ecto.Query, only: [from: 2, where: 3]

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

    query |> repo.all() |> Enum.map(&bgp_to_map/1)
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

    periods =
      [
        %{period: "1h", up: totals.up, down: totals.down, flaps: totals.flaps_1h},
        %{period: "24h", up: totals.up, down: totals.down, flaps: totals.flaps_24h},
        %{
          period: "7d",
          up: totals.up,
          down: totals.down,
          flaps: totals.flaps_24h
        }
      ]

    %{totals: totals, by_os: by_os, periods: periods}
  end

  @doc """
  Returns recent BGP update series points keyed by `{device_uid, peer_ip}` for
  sparkline rendering.
  """
  @spec bgp_update_sparklines([map()], keyword()) :: %{{String.t(), String.t()} => [number()]}
  def bgp_update_sparklines(peers, opts \\ []) when is_list(peers) do
    repo = Keyword.get(opts, :repo, Repo)
    device_uids = peers |> Enum.map(& &1.device_uid) |> Enum.uniq()

    if device_uids == [] do
      %{}
    else
      sql = """
      SELECT device_id, COALESCE(target_device_ip, tags->>'peer_ip', '') AS peer_ip, value
      FROM platform.timeseries_metrics
      WHERE metric_name IN ('routing.bgp.updates_in', 'routing.bgp.updates_out')
        AND device_id = ANY($1)
        AND "timestamp" >= now() - interval '24 hours'
      ORDER BY "timestamp" ASC
      LIMIT 2000
      """

      case repo.query(sql, [device_uids]) do
        {:ok, %{rows: rows}} ->
          rows
          |> Enum.group_by(fn [dev, peer, _val] -> {dev, peer} end, fn [_dev, _peer, val] ->
            val || 0.0
          end)
          |> Map.new(fn {k, vals} -> {k, Enum.take(vals, -12)} end)

        _ ->
          %{}
      end
    end
  end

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
