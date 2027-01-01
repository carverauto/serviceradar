defmodule ServiceRadar.Routing.BgpPrecedence.BmpReconcile do
  @moduledoc false

  alias ServiceRadar.Repo

  def reconcile_bmp_identities([], _opts), do: :ok

  def reconcile_bmp_identities(identities, opts) when is_list(identities) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    unique =
      identities
      |> Enum.filter(fn
        {dev, vrf, peer} when is_binary(dev) and dev != "" and is_binary(peer) and peer != "" ->
          is_binary(vrf) and vrf != ""

        _ ->
          false
      end)
      |> Enum.uniq()

    Enum.reduce_while(unique, :ok, fn {device_uid, vrf, peer_ip}, :ok ->
      case reconcile_single(repo, device_uid, vrf, peer_ip, now) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp reconcile_single(repo, device_uid, vrf, peer_ip, now) do
    live_sql = """
    SELECT
      s.router_ip,
      s.local_asn,
      s.peer_asn,
      s.peer_bgp_id,
      s.state,
      s.last_reason,
      s.last_transition_at,
      s.updated_at,
      s.connection_id,
      s.peer_type
    FROM platform.bmp_peer_sessions s
    WHERE COALESCE(NULLIF(s.device_uid, ''), s.router_ip) = $1
      AND (CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
                THEN s.peer_distinguisher ELSE 'default' END) = $2
      AND s.peer_ip = $3
      AND s.confidence = 'live'
    ORDER BY
      COALESCE(s.last_transition_at, s.updated_at) DESC NULLS LAST,
      CASE WHEN lower(s.state) = 'up' THEN 1 ELSE 0 END DESC,
      s.updated_at DESC NULLS LAST,
      s.id DESC
    LIMIT 1
    """

    case repo.query(live_sql, [device_uid, vrf, peer_ip]) do
      {:ok,
       %{
         rows: [
           [
             router_ip,
             local_asn,
             peer_asn,
             peer_bgp_id,
             state,
             last_reason,
             last_transition_at,
             updated_at,
             connection_id,
             peer_type
           ]
         ]
       }} ->
        replace_canonical_peer(
          repo,
          %{
            device_uid: device_uid,
            vrf: vrf,
            peer_ip: peer_ip,
            local_ip: router_ip,
            local_asn: local_asn,
            remote_asn: peer_asn,
            remote_bgp_id: peer_bgp_id,
            state: normalize_state(state),
            last_error: last_reason,
            last_transition_at: last_transition_at,
            observed_at: last_transition_at || updated_at || now,
            metadata:
              %{"bmp_connection_id" => connection_id, "bmp_peer_type" => peer_type}
              |> Enum.reject(fn {_k, v} -> is_nil(v) end)
              |> Map.new()
          },
          now
        )

      {:ok, %{rows: []}} ->
        delete_sql = """
        DELETE FROM platform.routing_bgp_peers
        WHERE device_uid = $1 AND vrf = $2 AND peer_ip = $3 AND source = 'bmp'
        """

        case repo.query(delete_sql, [device_uid, vrf, peer_ip]) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp replace_canonical_peer(repo, peer, now) do
    sql = """
    INSERT INTO platform.routing_bgp_peers (
      id, device_uid, vrf, peer_ip, local_ip, local_asn, remote_asn, remote_bgp_id,
      state, admin_status, source, address_families,
      prefixes_received, prefixes_accepted, prefixes_advertised,
      updates_in, updates_out, uptime_seconds,
      last_error, last_transition_at, observed_at, metadata, inserted_at, updated_at
    )
    VALUES (
      gen_random_uuid(), $1, $2, $3, $4, $5, $6, $7,
      $8, 'enabled', 'bmp', '{}'::jsonb,
      0, 0, 0, 0, 0, 0,
      $9, $10, $11, $12::jsonb, $13, $13
    )
    ON CONFLICT (device_uid, vrf, peer_ip) DO UPDATE SET
      local_ip = COALESCE(EXCLUDED.local_ip, platform.routing_bgp_peers.local_ip),
      local_asn = COALESCE(EXCLUDED.local_asn, platform.routing_bgp_peers.local_asn),
      remote_asn = COALESCE(EXCLUDED.remote_asn, platform.routing_bgp_peers.remote_asn),
      remote_bgp_id = COALESCE(EXCLUDED.remote_bgp_id, platform.routing_bgp_peers.remote_bgp_id),
      state = EXCLUDED.state,
      admin_status = EXCLUDED.admin_status,
      source = 'bmp',
      last_error = EXCLUDED.last_error,
      last_transition_at = EXCLUDED.last_transition_at,
      observed_at = EXCLUDED.observed_at,
      metadata = platform.routing_bgp_peers.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    params = [
      peer.device_uid,
      peer.vrf,
      peer.peer_ip,
      peer.local_ip,
      peer.local_asn,
      peer.remote_asn,
      peer.remote_bgp_id,
      peer.state,
      peer.last_error,
      peer.last_transition_at,
      peer.observed_at,
      peer.metadata,
      now
    ]

    case repo.query(sql, params) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_state("up"), do: "established"
  defp normalize_state("UP"), do: "established"
  defp normalize_state("ESTABLISHED"), do: "established"
  defp normalize_state(state) when is_binary(state), do: String.downcase(String.trim(state))
  defp normalize_state(_), do: "unknown"
end
