defmodule ServiceRadar.Routing.SnapshotIngestor do
  @moduledoc """
  Ingests control-plane routing snapshots (SNMP mapper and gNMI updates) into
  canonical CNPG current-state tables and emits routing telemetry and state
  transitions to JetStream (`ROUTING_TELEMETRY`, `routing.telemetry.>`).
  """

  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.Routing.TelemetryPublisher

  require Logger

  @doc """
  Ingests a `mapper_routing_snapshot` status message arriving from an edge agent.
  """
  @spec ingest_status(map(), keyword()) :: :ok | {:error, term()}
  def ingest_status(status, opts \\ [])

  def ingest_status(%{message: message}, opts) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, %{} = snapshot} ->
        ingest_snapshot(snapshot, opts)

      {:error, reason} ->
        Logger.warning("routing snapshot decode failed", reason: inspect(reason))
        {:error, {:invalid_json, reason}}
    end
  end

  def ingest_status(_status, _opts), do: :ok

  @doc """
  Persists one routing snapshot (BGP, IGP, BFD, L2VPN) for a device and
  publishes BGP samples plus IGP/BFD state transitions over JetStream.
  """
  @spec ingest_snapshot(map(), keyword()) :: :ok | {:error, term()}
  def ingest_snapshot(snapshot, opts \\ []) when is_map(snapshot) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    observed_at = parse_timestamp(get_val(snapshot, :observed_at)) || now
    device_uid = to_string(get_val(snapshot, :device_uid) || "")

    if device_uid == "" do
      {:error, :missing_device_uid}
    else
      bgp_peers = get_list(snapshot, :bgp_peers)
      igp_adjacencies = get_list(snapshot, :igp_adjacencies)
      bfd_sessions = get_list(snapshot, :bfd_sessions)
      l2vpn_services = get_list(snapshot, :l2vpn_services)

      with :ok <- ingest_bgp(repo, device_uid, observed_at, now, bgp_peers, opts),
           :ok <- ingest_igp(repo, device_uid, observed_at, now, igp_adjacencies, opts),
           :ok <- ingest_bfd(repo, device_uid, observed_at, now, bfd_sessions, opts) do
        ingest_l2vpn(repo, device_uid, observed_at, now, l2vpn_services)
      end
    end
  end

  @doc """
  Projects a gNMI control-plane routing event (`bgp_session_state`,
  `isis_adjacency_state`, `ospf_neighbor_state`, `bfd_session_state`) into
  canonical current-state tables with `source: "gnmi"` and emits JetStream
  routing telemetry.
  """
  @spec ingest_gnmi_event(map(), keyword()) :: :ok | {:error, term()}
  def ingest_gnmi_event(event, opts \\ []) when is_map(event) do
    device_uid = to_string(get_val(event, :device_uid) || "")
    observed_at = parse_timestamp(get_val(event, :observed_at)) || DateTime.utc_now()
    kind = to_string(get_val(event, :event_kind) || get_val(event, :kind) || "")

    case kind do
      "bgp_session_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            bgp_peers: [
              %{
                vrf: get_val(event, :vrf) || "default",
                peer_ip: get_val(event, :peer_ip),
                local_ip: get_val(event, :local_ip),
                remote_asn: get_val(event, :remote_asn),
                state: get_val(event, :state),
                prefixes_received: get_opt_int(event, :prefixes_received),
                prefixes_accepted: get_opt_int(event, :prefixes_accepted),
                prefixes_advertised: get_opt_int(event, :prefixes_advertised),
                updates_in: get_opt_int(event, :updates_in),
                updates_out: get_opt_int(event, :updates_out),
                uptime_seconds: get_opt_int(event, :uptime_seconds),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      "isis_adjacency_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            igp_adjacencies: [
              %{
                protocol: "isis",
                level_or_area: get_val(event, :level_or_area) || "L1/L2",
                interface_name: get_val(event, :interface_name) || "",
                neighbor_id: get_val(event, :neighbor_id) || "",
                neighbor_ip: get_val(event, :neighbor_ip),
                state: get_val(event, :state),
                uptime_seconds: get_val(event, :uptime_seconds),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      "ospf_neighbor_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            igp_adjacencies: [
              %{
                protocol: get_val(event, :protocol) || "ospf",
                level_or_area: get_val(event, :level_or_area) || "0.0.0.0",
                interface_name: get_val(event, :interface_name) || "",
                neighbor_id: get_val(event, :neighbor_id) || "",
                neighbor_ip: get_val(event, :neighbor_ip),
                state: get_val(event, :state),
                uptime_seconds: get_val(event, :uptime_seconds),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      "bfd_session_state" ->
        ingest_snapshot(
          %{
            device_uid: device_uid,
            observed_at: observed_at,
            bfd_sessions: [
              %{
                vrf: get_val(event, :vrf) || "default",
                local_ip: get_val(event, :local_ip) || "",
                remote_ip: get_val(event, :remote_ip) || "",
                interface_name: get_val(event, :interface_name) || "",
                local_disc: get_opt_int(event, :local_disc),
                remote_disc: get_opt_int(event, :remote_disc),
                state: get_val(event, :state),
                source: "gnmi"
              }
            ]
          },
          opts
        )

      _ ->
        :ok
    end
  end

  defp ingest_bgp(_repo, _device_uid, _observed_at, _now, [], _opts), do: :ok

  defp ingest_bgp(repo, device_uid, observed_at, now, peers, opts) do
    normalized =
      peers
      |> Enum.map(fn peer ->
        %{
          device_uid: device_uid,
          vrf: get_val(peer, :vrf) || "default",
          peer_ip: get_val(peer, :peer_ip) || "",
          local_ip: get_val(peer, :local_ip),
          local_asn: get_val(peer, :local_asn),
          remote_asn: get_val(peer, :remote_asn),
          remote_bgp_id: get_val(peer, :remote_bgp_id),
          state: get_val(peer, :state) || "unknown",
          admin_status: get_val(peer, :admin_status) || "enabled",
          source: get_val(peer, :source) || "snmp",
          address_families: get_map(peer, :address_families),
          prefixes_received: get_opt_int(peer, :prefixes_received),
          prefixes_accepted: get_opt_int(peer, :prefixes_accepted),
          prefixes_advertised: get_opt_int(peer, :prefixes_advertised),
          updates_in: get_opt_int(peer, :updates_in),
          updates_out: get_opt_int(peer, :updates_out),
          uptime_seconds: get_opt_int(peer, :uptime_seconds),
          last_error: get_val(peer, :last_error),
          last_transition_at: parse_timestamp(get_val(peer, :last_transition_at)),
          observed_at: observed_at,
          metadata: get_map(peer, :metadata)
        }
      end)
      |> Enum.reject(&(&1.peer_ip == ""))

    run_in_tx(repo, fn ->
      with {:ok, _count} <- BgpPrecedence.upsert_peers(normalized, repo: repo, now: now) do
        pub_opts = publish_opts(opts)

        Enum.reduce_while(normalized, :ok, fn peer, :ok ->
          sample =
            %{
              "device_uid" => peer.device_uid,
              "vrf" => peer.vrf,
              "peer_ip" => peer.peer_ip,
              "remote_asn" => peer.remote_asn,
              "state" => peer.state,
              "source" => peer.source,
              "observed_at" => DateTime.to_iso8601(observed_at)
            }
            |> maybe_put("prefixes_received", peer.prefixes_received)
            |> maybe_put("prefixes_accepted", peer.prefixes_accepted)
            |> maybe_put("prefixes_advertised", peer.prefixes_advertised)
            |> maybe_put("updates_in", peer.updates_in)
            |> maybe_put("updates_out", peer.updates_out)

          case TelemetryPublisher.publish_bgp_sample(sample, pub_opts) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
      end
    end)
  end

  defp ingest_igp(_repo, _device_uid, _observed_at, _now, [], _opts), do: :ok

  defp ingest_igp(repo, device_uid, observed_at, now, adjs, opts) do
    run_in_tx(repo, fn ->
      prior_states = fetch_prior_igp_states(repo, device_uid)
      pub_opts = publish_opts(opts)

      sql = """
      INSERT INTO platform.routing_igp_adjacencies (
        id, device_uid, protocol, level_or_area, interface_name, neighbor_id,
        neighbor_ip, neighbor_system_name, state, uptime_seconds, metric, source,
        last_transition_at, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (
        gen_random_uuid(), $1, $2, $3, $4, $5,
        $6, $7, $8, CASE WHEN $8 IN ('up', 'full') THEN COALESCE($9::bigint, 0) ELSE 0 END, $10, $11,
        $12, $13, $14::jsonb, $15, $15
      )
      ON CONFLICT (device_uid, protocol, level_or_area, interface_name, neighbor_id) DO UPDATE SET
        neighbor_ip = COALESCE(EXCLUDED.neighbor_ip, platform.routing_igp_adjacencies.neighbor_ip),
        neighbor_system_name = COALESCE(EXCLUDED.neighbor_system_name, platform.routing_igp_adjacencies.neighbor_system_name),
        state = EXCLUDED.state,
        uptime_seconds = CASE
          WHEN EXCLUDED.state NOT IN ('up', 'full')
            THEN 0
          WHEN $9::bigint IS NOT NULL
            THEN $9::bigint
          WHEN EXCLUDED.state <> platform.routing_igp_adjacencies.state
            THEN 0
          ELSE GREATEST(
            platform.routing_igp_adjacencies.uptime_seconds,
            GREATEST(
              0,
              EXTRACT(EPOCH FROM (
                EXCLUDED.observed_at - COALESCE(
                  platform.routing_igp_adjacencies.last_transition_at,
                  platform.routing_igp_adjacencies.inserted_at
                )
              ))::bigint
            )
          )
        END,
        metric = COALESCE(EXCLUDED.metric, platform.routing_igp_adjacencies.metric),
        source = EXCLUDED.source,
        last_transition_at = CASE
          WHEN EXCLUDED.state <> platform.routing_igp_adjacencies.state
          THEN EXCLUDED.observed_at
          ELSE platform.routing_igp_adjacencies.last_transition_at
        END,
        observed_at = EXCLUDED.observed_at,
        metadata = platform.routing_igp_adjacencies.metadata || EXCLUDED.metadata,
        updated_at = EXCLUDED.updated_at
      WHERE EXCLUDED.observed_at >= platform.routing_igp_adjacencies.observed_at
      """

      Enum.reduce_while(adjs, :ok, fn adj, :ok ->
        protocol = normalize_igp_protocol(get_val(adj, :protocol))
        level_or_area = to_string(get_val(adj, :level_or_area) || "")
        if_name = to_string(get_val(adj, :interface_name) || "")
        neighbor_id = to_string(get_val(adj, :neighbor_id) || "")
        new_state = normalize_state(get_val(adj, :state))
        source = normalize_igp_source(get_val(adj, :source))
        key = {protocol, level_or_area, if_name, neighbor_id}
        {old_state, prior_observed_at} = Map.get(prior_states, key, {nil, nil})

        cond do
          neighbor_id == "" ->
            {:cont, :ok}

          stale_observation?(prior_observed_at, observed_at) ->
            {:cont, :ok}

          true ->
            observed_uptime =
              if new_state in ["up", "full"], do: get_opt_int(adj, :uptime_seconds), else: 0

            params = [
              device_uid,
              protocol,
              level_or_area,
              if_name,
              neighbor_id,
              get_val(adj, :neighbor_ip),
              get_val(adj, :neighbor_system_name),
              new_state,
              observed_uptime,
              get_val(adj, :metric),
              source,
              observed_at,
              observed_at,
              get_map(adj, :metadata),
              now
            ]

            case repo.query(sql, params) do
              {:ok, %{num_rows: n}} when is_integer(n) and n > 0 ->
                if old_state == new_state do
                  {:cont, :ok}
                else
                  case TelemetryPublisher.publish_igp_transition(
                         %{
                           "device_uid" => device_uid,
                           "protocol" => protocol,
                           "level_or_area" => level_or_area,
                           "interface_name" => if_name,
                           "neighbor_id" => neighbor_id,
                           "old_state" => old_state || "unknown",
                           "new_state" => new_state,
                           "observed_at" => DateTime.to_iso8601(observed_at)
                         },
                         pub_opts
                       ) do
                    :ok -> {:cont, :ok}
                    {:error, reason} -> {:halt, {:error, reason}}
                  end
                end

              {:ok, _} ->
                {:cont, :ok}

              {:error, reason} ->
                {:halt, {:error, reason}}
            end
        end
      end)
    end)
  end

  defp ingest_bfd(_repo, _device_uid, _observed_at, _now, [], _opts), do: :ok

  defp ingest_bfd(repo, device_uid, observed_at, now, sessions, opts) do
    run_in_tx(repo, fn ->
      {prior_by_key, prior_by_disc} = fetch_prior_bfd_states(repo, device_uid)
      pub_opts = publish_opts(opts)

      sql = """
      INSERT INTO platform.routing_bfd_sessions (
        id, device_uid, vrf, local_ip, remote_ip, interface_name,
        local_disc, remote_disc, state, diagnostic,
        min_tx_ms, min_rx_ms, detect_multiplier,
        flaps_1h, flaps_24h, is_flapping, source,
        last_transition_at, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (
        gen_random_uuid(), $1, $2, $3, $4, $5,
        $6, $7, $8, $9,
        $10, $11, $12,
        0, 0, false, $13,
        $14, $15, $16::jsonb, $17, $17
      )
      ON CONFLICT (device_uid, vrf, local_ip, remote_ip, interface_name) DO UPDATE SET
        local_disc = COALESCE(EXCLUDED.local_disc, platform.routing_bfd_sessions.local_disc),
        remote_disc = COALESCE(EXCLUDED.remote_disc, platform.routing_bfd_sessions.remote_disc),
        state = EXCLUDED.state,
        diagnostic = COALESCE(EXCLUDED.diagnostic, platform.routing_bfd_sessions.diagnostic),
        min_tx_ms = COALESCE(EXCLUDED.min_tx_ms, platform.routing_bfd_sessions.min_tx_ms),
        min_rx_ms = COALESCE(EXCLUDED.min_rx_ms, platform.routing_bfd_sessions.min_rx_ms),
        detect_multiplier = COALESCE(EXCLUDED.detect_multiplier, platform.routing_bfd_sessions.detect_multiplier),
        source = EXCLUDED.source,
        last_transition_at = CASE
          WHEN EXCLUDED.state <> platform.routing_bfd_sessions.state
          THEN EXCLUDED.observed_at
          ELSE platform.routing_bfd_sessions.last_transition_at
        END,
        observed_at = EXCLUDED.observed_at,
        metadata = platform.routing_bfd_sessions.metadata || EXCLUDED.metadata,
        updated_at = EXCLUDED.updated_at
      WHERE EXCLUDED.observed_at >= platform.routing_bfd_sessions.observed_at
      """

      Enum.reduce_while(sessions, :ok, fn sess, :ok ->
        vrf = to_string(get_val(sess, :vrf) || "default")
        raw_local_ip = to_string(get_val(sess, :local_ip) || "")
        raw_remote_ip = to_string(get_val(sess, :remote_ip) || "")
        raw_if_name = to_string(get_val(sess, :interface_name) || "")
        local_disc = get_opt_int(sess, :local_disc)
        remote_disc = get_opt_int(sess, :remote_disc)

        {local_ip, remote_ip, if_name} =
          resolve_bfd_identity(
            vrf,
            raw_local_ip,
            raw_remote_ip,
            raw_if_name,
            local_disc,
            prior_by_disc
          )

        new_state = normalize_state(get_val(sess, :state))
        source = normalize_igp_source(get_val(sess, :source))
        key = {vrf, local_ip, remote_ip, if_name}
        {old_state, prior_observed_at} = Map.get(prior_by_key, key, {nil, nil})

        cond do
          not valid_ip?(remote_ip) ->
            {:cont, :ok}

          stale_observation?(prior_observed_at, observed_at) ->
            {:cont, :ok}

          true ->
            transition_at = if old_state == new_state, do: nil, else: observed_at

            params = [
              device_uid,
              vrf,
              local_ip,
              remote_ip,
              if_name,
              local_disc,
              remote_disc,
              new_state,
              get_val(sess, :diagnostic),
              get_val(sess, :min_tx_ms),
              get_val(sess, :min_rx_ms),
              get_val(sess, :detect_multiplier),
              source,
              transition_at,
              observed_at,
              get_map(sess, :metadata),
              now
            ]

            case repo.query(sql, params) do
              {:ok, %{num_rows: n}} when is_integer(n) and n > 0 ->
                case TelemetryPublisher.publish_bfd_transition(
                       %{
                         "device_uid" => device_uid,
                         "vrf" => vrf,
                         "local_ip" => local_ip,
                         "remote_ip" => remote_ip,
                         "interface_name" => if_name,
                         "old_state" => old_state || new_state,
                         "new_state" => new_state,
                         "transitioned" => old_state != nil and old_state != new_state,
                         "observed_at" => DateTime.to_iso8601(observed_at)
                       },
                       pub_opts
                     ) do
                  :ok -> {:cont, :ok}
                  {:error, reason} -> {:halt, {:error, reason}}
                end

              {:ok, _} ->
                {:cont, :ok}

              {:error, reason} ->
                {:halt, {:error, reason}}
            end
        end
      end)
    end)
  end

  defp ingest_l2vpn(_repo, _device_uid, _observed_at, _now, []), do: :ok

  defp ingest_l2vpn(repo, device_uid, observed_at, now, services) do
    sql = """
    INSERT INTO platform.routing_l2vpn_services (
      id, device_uid, service_type, service_name, service_id, vrf_rd,
      oper_state, admin_state, pe_count, attachment_circuits,
      mac_fdb_count, mac_fdb_limit, source, observed_at, metadata,
      inserted_at, updated_at
    )
    VALUES (
      gen_random_uuid(), $1, $2, $3, $4, $5,
      $6, $7, $8, $9,
      $10, $11, $12, $13, $14::jsonb,
      $15, $15
    )
    ON CONFLICT (device_uid, service_type, service_name) DO UPDATE SET
      service_id = COALESCE(EXCLUDED.service_id, platform.routing_l2vpn_services.service_id),
      vrf_rd = COALESCE(EXCLUDED.vrf_rd, platform.routing_l2vpn_services.vrf_rd),
      oper_state = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.oper_state ELSE platform.routing_l2vpn_services.oper_state END,
      admin_state = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.admin_state ELSE platform.routing_l2vpn_services.admin_state END,
      pe_count = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.pe_count ELSE platform.routing_l2vpn_services.pe_count END,
      attachment_circuits = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.attachment_circuits ELSE platform.routing_l2vpn_services.attachment_circuits END,
      mac_fdb_count = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN EXCLUDED.mac_fdb_count ELSE platform.routing_l2vpn_services.mac_fdb_count END,
      mac_fdb_limit = CASE WHEN EXCLUDED.observed_at >= platform.routing_l2vpn_services.observed_at
        THEN COALESCE(EXCLUDED.mac_fdb_limit, platform.routing_l2vpn_services.mac_fdb_limit)
        ELSE platform.routing_l2vpn_services.mac_fdb_limit END,
      observed_at = GREATEST(EXCLUDED.observed_at, platform.routing_l2vpn_services.observed_at),
      metadata = platform.routing_l2vpn_services.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    Enum.reduce_while(services, :ok, fn svc, :ok ->
      svc_type = normalize_l2vpn_type(get_val(svc, :service_type))
      svc_name = to_string(get_val(svc, :service_name) || "")

      if svc_name == "" do
        {:cont, :ok}
      else
        circuits =
          case get_val(svc, :attachment_circuits) do
            list when is_list(list) -> Enum.filter(list, &is_map/1)
            _ -> []
          end

        params = [
          device_uid,
          svc_type,
          svc_name,
          get_val(svc, :service_id),
          get_val(svc, :vrf_rd),
          normalize_state(get_val(svc, :oper_state)),
          normalize_state(get_val(svc, :admin_state)),
          get_int(svc, :pe_count, 0),
          circuits,
          get_int(svc, :mac_fdb_count, 0),
          get_val(svc, :mac_fdb_limit),
          normalize_igp_source(get_val(svc, :source)),
          observed_at,
          get_map(svc, :metadata),
          now
        ]

        case repo.query(sql, params) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    end)
  end

  defp fetch_prior_igp_states(repo, device_uid) do
    sql = """
    SELECT protocol, level_or_area, interface_name, neighbor_id, state, observed_at
    FROM platform.routing_igp_adjacencies
    WHERE device_uid = $1
    """

    case repo.query(sql, [device_uid]) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn
          [proto, area, if_name, nbr_id, state, obs_at] ->
            {{proto, area, if_name, nbr_id}, {state, parse_timestamp(obs_at)}}

          [proto, area, if_name, nbr_id, state] ->
            {{proto, area, if_name, nbr_id}, {state, nil}}
        end)

      _ ->
        %{}
    end
  end

  defp fetch_prior_bfd_states(repo, device_uid) do
    sql = """
    SELECT vrf, local_ip, remote_ip, interface_name, local_disc, state, observed_at
    FROM platform.routing_bfd_sessions
    WHERE device_uid = $1
    """

    case repo.query(sql, [device_uid]) do
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, {%{}, %{}}, fn
          [vrf, local_ip, remote_ip, if_name, local_disc, state, obs_at], {by_key, by_disc} ->
            next_key =
              Map.put(
                by_key,
                {vrf, local_ip, remote_ip, if_name},
                {state, parse_timestamp(obs_at)}
              )

            next_disc =
              if is_integer(local_disc) and local_disc > 0 do
                identity = {local_ip, remote_ip, if_name}

                by_disc
                |> Map.put({vrf, if_name, local_disc}, identity)
                |> Map.put_new({vrf, local_disc}, identity)
              else
                by_disc
              end

            {next_key, next_disc}

          [vrf, local_ip, remote_ip, if_name, state], {by_key, by_disc} ->
            {Map.put(by_key, {vrf, local_ip, remote_ip, if_name}, {state, nil}), by_disc}

          _, acc ->
            acc
        end)

      _ ->
        {%{}, %{}}
    end
  end

  defp resolve_bfd_identity(_vrf, local_ip, remote_ip, if_name, _local_disc, _prior_by_disc)
       when remote_ip != "" do
    {local_ip, remote_ip, if_name}
  end

  defp resolve_bfd_identity(vrf, local_ip, "", if_name, local_disc, prior_by_disc)
       when is_integer(local_disc) and local_disc > 0 do
    case Map.get(prior_by_disc, {vrf, if_name, local_disc}) ||
           Map.get(prior_by_disc, {vrf, local_disc}) do
      {resolved_local, resolved_remote, resolved_if} ->
        {if(local_ip == "", do: resolved_local, else: local_ip), resolved_remote,
         if(if_name == "", do: resolved_if, else: if_name)}

      nil ->
        {local_ip, "", if_name}
    end
  end

  defp resolve_bfd_identity(vrf, local_ip, remote_ip, if_name, _local_disc, _prior_by_disc) do
    _ = vrf
    {local_ip, remote_ip, if_name}
  end

  defp valid_ip?(ip) when is_binary(ip) do
    trimmed = String.trim(ip)

    trimmed != "" and
      match?({:ok, _}, :inet.parse_address(String.to_charlist(trimmed)))
  end

  defp valid_ip?(_), do: false

  defp stale_observation?(%DateTime{} = prior, %DateTime{} = incoming) do
    DateTime.before?(incoming, prior)
  end

  defp stale_observation?(_, _), do: false

  defp publish_opts(opts) do
    Keyword.take(opts, [:publish, :in_transaction?, :enqueue, :after_publish])
  end

  defp run_in_tx(repo, fun) do
    if Code.ensure_loaded?(repo) and function_exported?(repo, :transaction, 1) do
      case repo.transaction(fn ->
             case fun.() do
               :ok -> :ok
               {:error, reason} -> repo.rollback(reason)
             end
           end) do
        {:ok, :ok} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      fun.()
    end
  end

  defp normalize_igp_protocol(p) when p in ["isis", "ospf", "ospfv3"], do: p

  defp normalize_igp_protocol(p) when is_binary(p),
    do: p |> String.downcase() |> normalize_igp_protocol_str()

  defp normalize_igp_protocol(_), do: "ospf"

  defp normalize_igp_protocol_str(p) when p in ["isis", "ospf", "ospfv3"], do: p
  defp normalize_igp_protocol_str(_), do: "ospf"

  defp normalize_l2vpn_type(t) when t in ["vpls", "vpws", "spbm", "vrf"], do: t

  defp normalize_l2vpn_type(t) when is_binary(t),
    do: t |> String.downcase() |> normalize_l2vpn_type_str()

  defp normalize_l2vpn_type(_), do: "vrf"

  defp normalize_l2vpn_type_str(t) when t in ["vpls", "vpws", "spbm", "vrf"], do: t
  defp normalize_l2vpn_type_str(_), do: "vrf"

  defp normalize_igp_source("gnmi"), do: "gnmi"
  defp normalize_igp_source(_), do: "snmp"

  defp normalize_state(val) when is_binary(val), do: val |> String.trim() |> String.downcase()
  defp normalize_state(_), do: "unknown"

  defp parse_timestamp(%DateTime{} = dt), do: dt

  defp parse_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_timestamp(_), do: nil

  defp get_list(map, key) do
    case get_val(map, key) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp get_map(map, key) do
    case get_val(map, key) do
      m when is_map(m) -> m
      _ -> %{}
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp get_opt_int(map, key) do
    case get_val(map, key) do
      v when is_integer(v) and v >= 0 -> v
      _ -> nil
    end
  end

  defp get_int(map, key, default) do
    case get_val(map, key) do
      v when is_integer(v) and v >= 0 -> v
      _ -> default
    end
  end

  defp get_val(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
