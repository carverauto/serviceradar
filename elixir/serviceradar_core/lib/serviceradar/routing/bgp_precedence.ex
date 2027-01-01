defmodule ServiceRadar.Routing.BgpPrecedence do
  @moduledoc """
  Unified BGP peer precedence logic across BMP, gNMI, and SNMP sources.

  Canonical key: `{device_uid, vrf, peer_ip}`.
  Precedence order: `bmp > gnmi > snmp`.
  Equal-precedence observations use freshness (`incoming.observed_at >= existing.observed_at`)
  so delayed samples never overwrite newer state, timestamps, counters, or metadata,
  while newer observations from the winning source may reset counters cleanly.
  """

  alias ServiceRadar.Repo

  @rank %{"bmp" => 3, "gnmi" => 2, "snmp" => 1}

  @type source :: String.t()

  @doc "Numeric rank for a BGP peer evidence source (`bmp` highest)."
  @spec rank(source() | atom() | nil) :: non_neg_integer()
  def rank(source) when is_atom(source), do: source |> Atom.to_string() |> rank()
  def rank(source) when is_binary(source), do: Map.get(@rank, String.downcase(source), 0)
  def rank(_), do: 0

  @doc """
  Returns true when an incoming observation from `incoming_source` may replace
  the stored record from `existing_source`.

  Higher-precedence sources always win. Equal-precedence sources replace only
  when `incoming_observed_at` is at least as fresh as `existing_observed_at`.
  """
  @spec replace?(source(), DateTime.t() | nil, source(), DateTime.t() | nil) :: boolean()
  def replace?(existing_source, existing_observed_at, incoming_source, incoming_observed_at) do
    existing_rank = rank(existing_source)
    incoming_rank = rank(incoming_source)

    cond do
      incoming_rank > existing_rank ->
        true

      incoming_rank < existing_rank ->
        false

      is_nil(existing_observed_at) or is_nil(incoming_observed_at) ->
        true

      true ->
        DateTime.compare(incoming_observed_at, existing_observed_at) != :lt
    end
  end

  @doc """
  Merges a list of BGP peer observation maps keyed by `{device_uid, vrf, peer_ip}`
  using deterministic `bmp > gnmi > snmp` precedence and freshness tie-breaking.
  """
  @spec merge_observations([map()]) :: [map()]
  def merge_observations(observations) when is_list(observations) do
    observations
    |> Enum.reduce(%{}, fn obs, acc ->
      candidate = normalize_observation(obs)
      key = {candidate.device_uid, candidate.vrf, candidate.peer_ip}

      case Map.get(acc, key) do
        nil ->
          Map.put(acc, key, candidate)

        existing ->
          if replace?(
               existing.source,
               existing.observed_at,
               candidate.source,
               candidate.observed_at
             ) do
            Map.put(acc, key, merge_winner(candidate, existing))
          else
            Map.put(acc, key, merge_winner(existing, candidate))
          end
      end
    end)
    |> Map.values()
    |> Enum.sort_by(&{&1.device_uid, &1.vrf, &1.peer_ip})
  end

  @doc "Resolves the canonical VRF label from a BMP peer distinguisher."
  @spec bmp_vrf(term(), String.t()) :: String.t()
  def bmp_vrf(peer_distinguisher, fallback \\ "default")

  def bmp_vrf(d, _fallback) when is_binary(d) and d not in ["", "0:0"], do: d
  def bmp_vrf(_d, fallback), do: normalize_vrf(fallback)

  @doc """
  Projects a single BMP peer session observation into `platform.routing_bgp_peers`.
  """
  @spec project_bmp_session(map(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def project_bmp_session(attrs, opts \\ []) when is_map(attrs) do
    device_uid = fetch(attrs, :device_uid) || fetch(attrs, :router_ip)
    peer_ip = fetch(attrs, :peer_ip)

    if is_binary(device_uid) and device_uid != "" and is_binary(peer_ip) and peer_ip != "" do
      vrf = bmp_vrf(fetch(attrs, :peer_distinguisher), fetch(attrs, :vrf) || "default")

      obs = %{
        device_uid: device_uid,
        vrf: vrf,
        peer_ip: peer_ip,
        local_ip: fetch(attrs, :router_ip),
        local_asn: fetch(attrs, :local_asn),
        remote_asn: fetch(attrs, :peer_asn) || fetch(attrs, :remote_asn),
        remote_bgp_id: fetch(attrs, :peer_bgp_id) || fetch(attrs, :remote_bgp_id),
        state: fetch(attrs, :state),
        admin_status: "enabled",
        source: "bmp",
        last_error: fetch(attrs, :last_reason) || fetch(attrs, :reason),
        last_transition_at: fetch(attrs, :last_transition_at) || fetch(attrs, :timestamp),
        observed_at: fetch(attrs, :observed_at) || fetch(attrs, :timestamp) || DateTime.utc_now(),
        metadata: %{
          "bmp_connection_id" => fetch(attrs, :connection_id),
          "bmp_peer_type" => fetch(attrs, :peer_type)
        }
      }

      upsert_peers([obs], opts)
    else
      {:ok, 0}
    end
  end

  @doc """
  Backfills existing rows from `platform.bmp_peer_sessions` into canonical
  `platform.routing_bgp_peers` using the same precedence-and-freshness rule.
  """
  @spec backfill_from_bmp_sessions(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def backfill_from_bmp_sessions(opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    sql = """
    INSERT INTO platform.routing_bgp_peers (
      id, device_uid, vrf, peer_ip, local_ip, local_asn, remote_asn, remote_bgp_id,
      state, admin_status, source, address_families,
      prefixes_received, prefixes_accepted, prefixes_advertised,
      updates_in, updates_out, uptime_seconds,
      last_error, last_transition_at, observed_at, metadata, inserted_at, updated_at
    )
    SELECT
      gen_random_uuid(),
      ranked.device_uid,
      ranked.vrf,
      ranked.peer_ip,
      ranked.router_ip,
      ranked.local_asn,
      ranked.peer_asn,
      ranked.peer_bgp_id,
      CASE WHEN lower(ranked.state) = 'up' THEN 'established' ELSE lower(ranked.state) END,
      'enabled',
      'bmp',
      '{}'::jsonb,
      0, 0, 0, 0, 0, 0,
      ranked.last_reason,
      ranked.last_transition_at,
      COALESCE(ranked.last_transition_at, ranked.updated_at, $1),
      jsonb_strip_nulls(jsonb_build_object('bmp_connection_id', ranked.connection_id, 'bmp_peer_type', ranked.peer_type)),
      $1,
      $1
    FROM (
      SELECT DISTINCT ON (
        COALESCE(NULLIF(s.device_uid, ''), s.router_ip),
        CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
             THEN s.peer_distinguisher ELSE 'default' END,
        s.peer_ip
      )
        COALESCE(NULLIF(s.device_uid, ''), s.router_ip) AS device_uid,
        CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
             THEN s.peer_distinguisher ELSE 'default' END AS vrf,
        s.peer_ip,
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
      WHERE COALESCE(NULLIF(s.device_uid, ''), s.router_ip) IS NOT NULL
        AND s.peer_ip IS NOT NULL
      ORDER BY
        COALESCE(NULLIF(s.device_uid, ''), s.router_ip),
        CASE WHEN s.peer_distinguisher IS NOT NULL AND s.peer_distinguisher NOT IN ('', '0:0')
             THEN s.peer_distinguisher ELSE 'default' END,
        s.peer_ip,
        COALESCE(s.last_transition_at, s.updated_at) DESC NULLS LAST,
        CASE WHEN lower(s.state) = 'up' THEN 1 ELSE 0 END DESC,
        s.updated_at DESC NULLS LAST,
        s.id DESC
    ) ranked
    ON CONFLICT (device_uid, vrf, peer_ip) DO UPDATE SET
      #{on_conflict_set_sql(:backfill)}
    """

    case repo.query(sql, [now]) do
      {:ok, %{num_rows: count}} -> {:ok, count}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Upserts a batch of BGP peer observations into `platform.routing_bgp_peers`
  enforcing `bmp > gnmi > snmp` precedence and freshness tie-breaking inside
  PostgreSQL `ON CONFLICT`.
  """
  @spec upsert_peers([map()], keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def upsert_peers(observations, opts \\ [])
  def upsert_peers([], _opts), do: {:ok, 0}

  def upsert_peers(observations, opts) when is_list(observations) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    merged = merge_observations(observations)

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
      $8, $9, $10, $11::jsonb,
      COALESCE($12::bigint, 0), COALESCE($13::bigint, 0), COALESCE($14::bigint, 0),
      COALESCE($15::bigint, 0), COALESCE($16::bigint, 0), COALESCE($17::bigint, 0),
      $18, $19, $20, $21::jsonb, $22, $22
    )
    ON CONFLICT (device_uid, vrf, peer_ip) DO UPDATE SET
      #{on_conflict_set_sql(:upsert)}
    """

    Enum.reduce_while(merged, {:ok, 0}, fn peer, {:ok, count} ->
      params = [
        peer.device_uid,
        peer.vrf,
        peer.peer_ip,
        peer.local_ip,
        peer.local_asn,
        peer.remote_asn,
        peer.remote_bgp_id,
        peer.state,
        peer.admin_status,
        peer.source,
        peer.address_families,
        peer.prefixes_received,
        peer.prefixes_accepted,
        peer.prefixes_advertised,
        peer.updates_in,
        peer.updates_out,
        peer.uptime_seconds,
        peer.last_error,
        peer.last_transition_at,
        peer.observed_at,
        peer.metadata,
        now
      ]

      case repo.query(sql, params) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp on_conflict_set_sql(mode) do
    inc = rank_case_sql("EXCLUDED.source")
    cur = rank_case_sql("platform.routing_bgp_peers.source")

    winner =
      "(#{inc} > #{cur} OR (#{inc} = #{cur} AND EXCLUDED.observed_at >= platform.routing_bgp_peers.observed_at))"

    counters_sql =
      case mode do
        :upsert ->
          """
          prefixes_received = #{counter_merge_sql(winner, "$12", "prefixes_received")},
          prefixes_accepted = #{counter_merge_sql(winner, "$13", "prefixes_accepted")},
          prefixes_advertised = #{counter_merge_sql(winner, "$14", "prefixes_advertised")},
          updates_in = #{counter_merge_sql(winner, "$15", "updates_in")},
          updates_out = #{counter_merge_sql(winner, "$16", "updates_out")},
          uptime_seconds = #{counter_merge_sql(winner, "$17", "uptime_seconds")},
          """

        :backfill ->
          """
          prefixes_received = platform.routing_bgp_peers.prefixes_received,
          prefixes_accepted = platform.routing_bgp_peers.prefixes_accepted,
          prefixes_advertised = platform.routing_bgp_peers.prefixes_advertised,
          updates_in = platform.routing_bgp_peers.updates_in,
          updates_out = platform.routing_bgp_peers.updates_out,
          uptime_seconds = platform.routing_bgp_peers.uptime_seconds,
          """
      end

    """
      local_ip = CASE WHEN #{winner}
        THEN COALESCE(EXCLUDED.local_ip, platform.routing_bgp_peers.local_ip)
        ELSE COALESCE(platform.routing_bgp_peers.local_ip, EXCLUDED.local_ip) END,
      local_asn = CASE WHEN #{winner}
        THEN COALESCE(EXCLUDED.local_asn, platform.routing_bgp_peers.local_asn)
        ELSE COALESCE(platform.routing_bgp_peers.local_asn, EXCLUDED.local_asn) END,
      remote_asn = CASE WHEN #{winner}
        THEN COALESCE(EXCLUDED.remote_asn, platform.routing_bgp_peers.remote_asn)
        ELSE COALESCE(platform.routing_bgp_peers.remote_asn, EXCLUDED.remote_asn) END,
      remote_bgp_id = CASE WHEN #{winner}
        THEN COALESCE(EXCLUDED.remote_bgp_id, platform.routing_bgp_peers.remote_bgp_id)
        ELSE COALESCE(platform.routing_bgp_peers.remote_bgp_id, EXCLUDED.remote_bgp_id) END,
      state = CASE WHEN #{winner}
        THEN EXCLUDED.state
        ELSE platform.routing_bgp_peers.state END,
      admin_status = CASE WHEN #{winner}
        THEN EXCLUDED.admin_status
        ELSE platform.routing_bgp_peers.admin_status END,
      source = CASE WHEN #{winner}
        THEN EXCLUDED.source
        ELSE platform.routing_bgp_peers.source END,
      address_families = CASE WHEN #{winner}
        THEN CASE WHEN EXCLUDED.address_families = '{}'::jsonb THEN platform.routing_bgp_peers.address_families ELSE EXCLUDED.address_families END
        ELSE CASE WHEN platform.routing_bgp_peers.address_families = '{}'::jsonb THEN EXCLUDED.address_families ELSE platform.routing_bgp_peers.address_families END END,
      #{counters_sql}
      last_error = CASE WHEN #{winner}
        THEN COALESCE(EXCLUDED.last_error, platform.routing_bgp_peers.last_error)
        ELSE platform.routing_bgp_peers.last_error END,
      last_transition_at = CASE WHEN #{winner}
        THEN COALESCE(EXCLUDED.last_transition_at, platform.routing_bgp_peers.last_transition_at)
        ELSE platform.routing_bgp_peers.last_transition_at END,
      observed_at = CASE WHEN #{winner}
        THEN EXCLUDED.observed_at
        ELSE platform.routing_bgp_peers.observed_at END,
      metadata = CASE WHEN #{winner}
        THEN platform.routing_bgp_peers.metadata || EXCLUDED.metadata
        ELSE EXCLUDED.metadata || platform.routing_bgp_peers.metadata END,
      updated_at = EXCLUDED.updated_at
    """
  end

  defp counter_merge_sql(winner, param, col) do
    "CASE WHEN #{winner} " <>
      "THEN CASE WHEN #{param}::bigint IS NOT NULL THEN GREATEST(#{param}::bigint, 0) ELSE platform.routing_bgp_peers.#{col} END " <>
      "WHEN platform.routing_bgp_peers.#{col} = 0 AND #{param}::bigint IS NOT NULL THEN GREATEST(#{param}::bigint, 0) " <>
      "ELSE platform.routing_bgp_peers.#{col} END"
  end

  defp rank_case_sql(col) do
    "CASE #{col} WHEN 'bmp' THEN 3 WHEN 'gnmi' THEN 2 WHEN 'snmp' THEN 1 ELSE 0 END"
  end

  defp merge_winner(winner, loser) do
    %{
      winner
      | local_ip: winner.local_ip || loser.local_ip,
        local_asn: winner.local_asn || loser.local_asn,
        remote_asn: winner.remote_asn || loser.remote_asn,
        remote_bgp_id: winner.remote_bgp_id || loser.remote_bgp_id,
        address_families:
          if(winner.address_families == %{},
            do: loser.address_families,
            else: winner.address_families
          ),
        prefixes_received: pick_measured(winner.prefixes_received, loser.prefixes_received),
        prefixes_accepted: pick_measured(winner.prefixes_accepted, loser.prefixes_accepted),
        prefixes_advertised: pick_measured(winner.prefixes_advertised, loser.prefixes_advertised),
        updates_in: pick_measured(winner.updates_in, loser.updates_in),
        updates_out: pick_measured(winner.updates_out, loser.updates_out),
        uptime_seconds: pick_measured(winner.uptime_seconds, loser.uptime_seconds),
        last_error: winner.last_error || loser.last_error,
        last_transition_at: winner.last_transition_at || loser.last_transition_at,
        metadata: Map.merge(loser.metadata, winner.metadata)
    }
  end

  defp pick_measured(nil, fallback), do: fallback
  defp pick_measured(val, _fallback), do: val

  defp normalize_observation(obs) do
    %{
      device_uid: to_string(fetch(obs, :device_uid) || ""),
      vrf: normalize_vrf(fetch(obs, :vrf)),
      peer_ip: to_string(fetch(obs, :peer_ip) || ""),
      local_ip: fetch(obs, :local_ip),
      local_asn: fetch(obs, :local_asn),
      remote_asn: fetch(obs, :remote_asn),
      remote_bgp_id: fetch(obs, :remote_bgp_id),
      state: normalize_state(fetch(obs, :state)),
      admin_status: to_string(fetch(obs, :admin_status) || "enabled"),
      source: obs |> fetch(:source) |> normalize_source(),
      address_families: normalize_map(fetch(obs, :address_families)),
      prefixes_received: to_opt_int(fetch(obs, :prefixes_received)),
      prefixes_accepted: to_opt_int(fetch(obs, :prefixes_accepted)),
      prefixes_advertised: to_opt_int(fetch(obs, :prefixes_advertised)),
      updates_in: to_opt_int(fetch(obs, :updates_in)),
      updates_out: to_opt_int(fetch(obs, :updates_out)),
      uptime_seconds: to_opt_int(fetch(obs, :uptime_seconds)),
      last_error: fetch(obs, :last_error),
      last_transition_at: parse_timestamp(fetch(obs, :last_transition_at)),
      observed_at: parse_timestamp(fetch(obs, :observed_at)) || DateTime.utc_now(),
      metadata: normalize_metadata(fetch(obs, :metadata))
    }
  end

  defp normalize_vrf(nil), do: "default"
  defp normalize_vrf(""), do: "default"
  defp normalize_vrf(vrf), do: to_string(vrf)

  defp normalize_source(src) when src in ["bmp", "gnmi", "snmp"], do: src
  defp normalize_source(src) when src in [:bmp, :gnmi, :snmp], do: Atom.to_string(src)

  defp normalize_source(src) when is_binary(src) do
    case String.downcase(String.trim(src)) do
      s when s in ["bmp", "gnmi", "snmp"] -> s
      _ -> "snmp"
    end
  end

  defp normalize_source(_), do: "snmp"

  defp normalize_state("up"), do: "established"
  defp normalize_state("UP"), do: "established"
  defp normalize_state("ESTABLISHED"), do: "established"
  defp normalize_state(state) when is_binary(state), do: String.downcase(String.trim(state))
  defp normalize_state(state) when is_atom(state), do: Atom.to_string(state)
  defp normalize_state(_), do: "unknown"

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_), do: %{}

  defp normalize_metadata(map) when is_map(map) do
    map
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_metadata(_), do: %{}

  defp parse_timestamp(%DateTime{} = dt), do: dt

  defp parse_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_timestamp(_), do: nil

  defp to_opt_int(val) when is_integer(val) and val >= 0, do: val
  defp to_opt_int(_), do: nil

  defp fetch(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end
end
