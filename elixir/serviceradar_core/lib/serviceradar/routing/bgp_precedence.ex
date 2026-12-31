defmodule ServiceRadar.Routing.BgpPrecedence do
  @moduledoc """
  Unified BGP peer precedence logic across BMP, gNMI, and SNMP sources.

  Canonical key: `{device_uid, vrf, peer_ip}`.
  Precedence order: `bmp > gnmi > snmp`.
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
  using deterministic `bmp > gnmi > snmp` precedence.
  """
  @spec merge_observations([map()]) :: [map()]
  def merge_observations(observations) when is_list(observations) do
    observations
    |> Enum.reduce(%{}, fn obs, acc ->
      key = identity_key(obs)

      case Map.get(acc, key) do
        nil ->
          Map.put(acc, key, normalize_observation(obs))

        existing ->
          candidate = normalize_observation(obs)

          if replace?(
               existing.source,
               existing.observed_at,
               candidate.source,
               candidate.observed_at
             ) do
            Map.put(acc, key, merge_fields(existing, candidate))
          else
            Map.put(acc, key, fill_missing(existing, candidate))
          end
      end
    end)
    |> Map.values()
    |> Enum.sort_by(&{&1.device_uid, &1.vrf, &1.peer_ip})
  end

  @doc """
  Upserts a batch of BGP peer observations into `platform.routing_bgp_peers`
  enforcing `bmp > gnmi > snmp` precedence inside PostgreSQL `ON CONFLICT`.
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
      $12, $13, $14,
      $15, $16, $17,
      $18, $19, $20, $21::jsonb, $22, $22
    )
    ON CONFLICT (device_uid, vrf, peer_ip) DO UPDATE SET
      local_ip = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN COALESCE(EXCLUDED.local_ip, platform.routing_bgp_peers.local_ip)
        ELSE COALESCE(platform.routing_bgp_peers.local_ip, EXCLUDED.local_ip) END,
      local_asn = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN COALESCE(EXCLUDED.local_asn, platform.routing_bgp_peers.local_asn)
        ELSE COALESCE(platform.routing_bgp_peers.local_asn, EXCLUDED.local_asn) END,
      remote_asn = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN COALESCE(EXCLUDED.remote_asn, platform.routing_bgp_peers.remote_asn)
        ELSE COALESCE(platform.routing_bgp_peers.remote_asn, EXCLUDED.remote_asn) END,
      remote_bgp_id = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN COALESCE(EXCLUDED.remote_bgp_id, platform.routing_bgp_peers.remote_bgp_id)
        ELSE COALESCE(platform.routing_bgp_peers.remote_bgp_id, EXCLUDED.remote_bgp_id) END,
      state = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN EXCLUDED.state
        ELSE platform.routing_bgp_peers.state END,
      admin_status = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN EXCLUDED.admin_status
        ELSE platform.routing_bgp_peers.admin_status END,
      source = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN EXCLUDED.source
        ELSE platform.routing_bgp_peers.source END,
      address_families = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN CASE WHEN EXCLUDED.address_families = '{}'::jsonb THEN platform.routing_bgp_peers.address_families ELSE EXCLUDED.address_families END
        ELSE CASE WHEN platform.routing_bgp_peers.address_families = '{}'::jsonb THEN EXCLUDED.address_families ELSE platform.routing_bgp_peers.address_families END END,
      prefixes_received = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN GREATEST(EXCLUDED.prefixes_received, 0)
        ELSE platform.routing_bgp_peers.prefixes_received END,
      prefixes_accepted = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN GREATEST(EXCLUDED.prefixes_accepted, 0)
        ELSE platform.routing_bgp_peers.prefixes_accepted END,
      prefixes_advertised = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN GREATEST(EXCLUDED.prefixes_advertised, 0)
        ELSE platform.routing_bgp_peers.prefixes_advertised END,
      updates_in = GREATEST(EXCLUDED.updates_in, platform.routing_bgp_peers.updates_in),
      updates_out = GREATEST(EXCLUDED.updates_out, platform.routing_bgp_peers.updates_out),
      uptime_seconds = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN GREATEST(EXCLUDED.uptime_seconds, 0)
        ELSE platform.routing_bgp_peers.uptime_seconds END,
      last_error = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN COALESCE(EXCLUDED.last_error, platform.routing_bgp_peers.last_error)
        ELSE platform.routing_bgp_peers.last_error END,
      last_transition_at = CASE WHEN #{rank_case_sql("EXCLUDED.source")} >= #{rank_case_sql("platform.routing_bgp_peers.source")}
        THEN COALESCE(EXCLUDED.last_transition_at, platform.routing_bgp_peers.last_transition_at)
        ELSE platform.routing_bgp_peers.last_transition_at END,
      observed_at = GREATEST(EXCLUDED.observed_at, platform.routing_bgp_peers.observed_at),
      metadata = platform.routing_bgp_peers.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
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
        Jason.encode!(peer.address_families),
        peer.prefixes_received,
        peer.prefixes_accepted,
        peer.prefixes_advertised,
        peer.updates_in,
        peer.updates_out,
        peer.uptime_seconds,
        peer.last_error,
        peer.last_transition_at,
        peer.observed_at,
        Jason.encode!(peer.metadata),
        now
      ]

      case repo.query(sql, params) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp rank_case_sql(col) do
    "CASE #{col} WHEN 'bmp' THEN 3 WHEN 'gnmi' THEN 2 WHEN 'snmp' THEN 1 ELSE 0 END"
  end

  defp identity_key(obs) do
    {
      fetch(obs, :device_uid) || "",
      normalize_vrf(fetch(obs, :vrf)),
      fetch(obs, :peer_ip) || ""
    }
  end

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
      prefixes_received: to_int(fetch(obs, :prefixes_received)),
      prefixes_accepted: to_int(fetch(obs, :prefixes_accepted)),
      prefixes_advertised: to_int(fetch(obs, :prefixes_advertised)),
      updates_in: to_int(fetch(obs, :updates_in)),
      updates_out: to_int(fetch(obs, :updates_out)),
      uptime_seconds: to_int(fetch(obs, :uptime_seconds)),
      last_error: fetch(obs, :last_error),
      last_transition_at: fetch(obs, :last_transition_at),
      observed_at: fetch(obs, :observed_at) || DateTime.utc_now(),
      metadata: normalize_map(fetch(obs, :metadata))
    }
  end

  defp merge_fields(lower, winner) do
    %{
      winner
      | local_ip: winner.local_ip || lower.local_ip,
        local_asn: winner.local_asn || lower.local_asn,
        remote_asn: winner.remote_asn || lower.remote_asn,
        remote_bgp_id: winner.remote_bgp_id || lower.remote_bgp_id,
        address_families:
          if(winner.address_families == %{},
            do: lower.address_families,
            else: winner.address_families
          ),
        updates_in: max(winner.updates_in, lower.updates_in),
        updates_out: max(winner.updates_out, lower.updates_out),
        metadata: Map.merge(lower.metadata, winner.metadata)
    }
  end

  defp fill_missing(winner, lower) do
    %{
      winner
      | local_ip: winner.local_ip || lower.local_ip,
        local_asn: winner.local_asn || lower.local_asn,
        remote_asn: winner.remote_asn || lower.remote_asn,
        remote_bgp_id: winner.remote_bgp_id || lower.remote_bgp_id,
        address_families:
          if(winner.address_families == %{},
            do: lower.address_families,
            else: winner.address_families
          ),
        metadata: Map.merge(lower.metadata, winner.metadata)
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
  defp normalize_state("ESTABLISHED"), do: "established"
  defp normalize_state(state) when is_binary(state), do: String.downcase(String.trim(state))
  defp normalize_state(state) when is_atom(state), do: Atom.to_string(state)
  defp normalize_state(_), do: "unknown"

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_), do: %{}

  defp to_int(val) when is_integer(val) and val >= 0, do: val
  defp to_int(_), do: 0

  defp fetch(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end
end
