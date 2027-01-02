defmodule ServiceRadar.Routing.Queries do
  @moduledoc """
  Shared read/query service for routing control-plane entities.

  Used by both authenticated HTTP/JSON controllers and LiveViews so filtering,
  pagination bounds, and summary calculations stay in one domain owner.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BfdFlapTracker
  alias ServiceRadar.Routing.BgpPeer
  alias ServiceRadar.Routing.IgpAdjacency
  alias ServiceRadar.Routing.L2vpnService
  alias ServiceRadar.Routing.Queries.BfdTelemetry
  alias ServiceRadar.Routing.Queries.BgpTelemetry
  alias ServiceRadar.Routing.Queries.Helpers

  @spec list_bgp_peers(keyword() | map(), keyword()) :: [map()]
  def list_bgp_peers(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Helpers.clamp_limit(Helpers.get_param(filters, :limit))
    offset = Helpers.clamp_offset(Helpers.get_param(filters, :offset))

    query =
      from(p in BgpPeer,
        order_by: [asc: p.device_uid, asc: p.vrf, asc: p.peer_ip, asc: p.id],
        limit: ^limit,
        offset: ^offset
      )
      |> Helpers.maybe_eq(:device_uid, Helpers.get_param(filters, :device_uid))
      |> Helpers.maybe_eq(:vrf, Helpers.get_param(filters, :vrf))
      |> Helpers.maybe_eq(:state, Helpers.get_param(filters, :state))
      |> Helpers.maybe_eq(:source, Helpers.get_param(filters, :source))
      |> Helpers.maybe_int_eq(:remote_asn, Helpers.get_param(filters, :remote_asn))

    query
    |> repo.all()
    |> Enum.map(&bgp_to_map/1)
    |> BgpTelemetry.enrich_bgp_peers_with_gnmi_metrics(opts)
  end

  @spec list_igp_adjacencies(keyword() | map(), keyword()) :: [map()]
  def list_igp_adjacencies(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Helpers.clamp_limit(Helpers.get_param(filters, :limit))
    offset = Helpers.clamp_offset(Helpers.get_param(filters, :offset))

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
      |> Helpers.maybe_eq(:device_uid, Helpers.get_param(filters, :device_uid))
      |> Helpers.maybe_eq(:protocol, Helpers.get_param(filters, :protocol))
      |> Helpers.maybe_eq(:state, Helpers.get_param(filters, :state))

    query |> repo.all() |> Enum.map(&igp_to_map/1)
  end

  @spec list_bfd_sessions(keyword() | map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_bfd_sessions(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    limit = Helpers.clamp_limit(Helpers.get_param(filters, :limit))
    offset = Helpers.clamp_offset(Helpers.get_param(filters, :offset))

    {clauses, params} =
      {[], [now]}
      |> maybe_add_sql_eq(
        "s.device_uid",
        Helpers.blank_to_nil(Helpers.get_param(filters, :device_uid))
      )
      |> maybe_add_sql_eq("s.state", Helpers.blank_to_nil(Helpers.get_param(filters, :state)))
      |> maybe_add_sql_eq(
        "s.is_flapping",
        Helpers.parse_optional_bool(Helpers.get_param(filters, :flapping))
      )

    where_sql = if clauses == [], do: "", else: "WHERE " <> Enum.join(clauses, " AND ")
    limit_idx = length(params) + 1
    offset_idx = length(params) + 2

    sql = """
    SELECT
      s.id, s.device_uid, s.vrf, s.local_ip, s.remote_ip, s.interface_name,
      s.local_disc, s.remote_disc, s.state, s.diagnostic,
      s.min_tx_ms, s.min_rx_ms, s.detect_multiplier,
      s.flaps_1h, s.flaps_24h, s.is_flapping, s.source,
      s.last_transition_at, s.observed_at, s.metadata
    FROM #{BfdFlapTracker.live_sessions_from_sql("$1")}
    #{where_sql}
    ORDER BY
      s.is_flapping DESC,
      s.flaps_1h DESC,
      s.device_uid ASC,
      s.vrf ASC,
      s.local_ip ASC,
      s.remote_ip ASC,
      s.interface_name ASC,
      s.id ASC
    LIMIT $#{limit_idx}
    OFFSET $#{offset_idx}
    """

    case Helpers.safe_query(repo, sql, params ++ [limit, offset]) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &bfd_row_to_map/1)}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected_query_result, other}}
    end
  end

  @spec list_l2vpn_services(keyword() | map(), keyword()) :: [map()]
  def list_l2vpn_services(filters \\ %{}, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Helpers.clamp_limit(Helpers.get_param(filters, :limit))
    offset = Helpers.clamp_offset(Helpers.get_param(filters, :offset))

    query =
      from(s in L2vpnService,
        order_by: [asc: s.device_uid, asc: s.service_type, asc: s.service_name, asc: s.id],
        limit: ^limit,
        offset: ^offset
      )
      |> Helpers.maybe_eq(:device_uid, Helpers.get_param(filters, :device_uid))
      |> Helpers.maybe_eq(:service_type, Helpers.get_param(filters, :service_type))
      |> Helpers.maybe_eq(:oper_state, Helpers.get_param(filters, :oper_state))

    query |> repo.all() |> Enum.map(&l2vpn_to_map/1)
  end

  @doc """
  Computes BFD device/OS health breakdowns and multi-period state counts (`1h`,
  `24h`, `7d`) for the BFD Session Monitor UI and API, scoped to any active
  `device_uid`, `state`, or `flapping` filters.
  """
  defdelegate bfd_health_summary(filters_or_opts \\ %{}, opts \\ []), to: BfdTelemetry

  @doc "Canonical identity key for a BFD session timeline entry."
  defdelegate bfd_session_key(session), to: BfdTelemetry

  @doc "Default empty multi-period (`1h`, `24h`, `7d`) BFD session timeline."
  defdelegate empty_bfd_periods(), to: BfdTelemetry

  @doc """
  Returns session-state timelines (`1h`, `24h`, `7d`) from the active telemetry
  backend (`:starrocks` or `:cnpg`), keyed by the result of `bfd_session_key/1`.
  """
  defdelegate bfd_session_timelines(sessions, opts \\ []), to: BfdTelemetry

  @doc """
  Returns recent BGP update series points keyed by `{device_uid, vrf, peer_ip}`
  for sparkline rendering, reading both `routing.bgp.updates_*` and
  `gnmi.routing.bgp.updates_*` from the active telemetry backend.
  """
  defdelegate bgp_update_sparklines(peers, opts \\ []), to: BgpTelemetry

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

  defp maybe_add_sql_eq(acc, _col, nil), do: acc

  defp maybe_add_sql_eq({clauses, params}, col, value) do
    idx = length(params) + 1
    {clauses ++ ["#{col} = $#{idx}"], params ++ [value]}
  end

  defp format_uuid(<<_::binary-size(16)>> = bin), do: Ecto.UUID.load!(bin)
  defp format_uuid(id), do: id

  defp bfd_row_to_map([
         id,
         device_uid,
         vrf,
         local_ip,
         remote_ip,
         interface_name,
         local_disc,
         remote_disc,
         state,
         diagnostic,
         min_tx_ms,
         min_rx_ms,
         detect_multiplier,
         flaps_1h,
         flaps_24h,
         is_flapping,
         source,
         last_transition_at,
         observed_at,
         metadata
       ]) do
    %{
      id: format_uuid(id),
      device_uid: device_uid,
      vrf: vrf,
      local_ip: local_ip,
      remote_ip: remote_ip,
      interface_name: interface_name,
      local_disc: local_disc,
      remote_disc: remote_disc,
      state: state,
      diagnostic: diagnostic,
      min_tx_ms: min_tx_ms,
      min_rx_ms: min_rx_ms,
      detect_multiplier: detect_multiplier,
      flaps_1h: flaps_1h || 0,
      flaps_24h: flaps_24h || 0,
      is_flapping: is_flapping == true,
      source: source,
      last_transition_at: last_transition_at,
      observed_at: observed_at,
      metadata: metadata || %{}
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
end
