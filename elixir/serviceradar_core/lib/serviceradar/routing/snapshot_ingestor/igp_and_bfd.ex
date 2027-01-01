defmodule ServiceRadar.Routing.SnapshotIngestor.IgpAndBfd do
  @moduledoc false

  alias ServiceRadar.Routing.BfdFlapTracker
  alias ServiceRadar.Routing.SnapshotIngestor.Normalize
  alias ServiceRadar.Routing.TelemetryPublisher

  def ingest_igp(_repo, _device_uid, _observed_at, _now, [], _opts), do: :ok

  def ingest_igp(repo, device_uid, observed_at, now, adjs, opts) do
    Normalize.run_in_tx(repo, fn ->
      prior_states = fetch_prior_igp_states(repo, device_uid)
      pub_opts = Normalize.publish_opts(opts)

      sql = """
      INSERT INTO platform.routing_igp_adjacencies (
        id, device_uid, protocol, level_or_area, interface_name, neighbor_id,
        neighbor_ip, neighbor_system_name, state, uptime_seconds, metric, source,
        last_transition_at, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (
        uuidv7(), $1, $2, $3, $4, $5,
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
        protocol = Normalize.normalize_igp_protocol(Normalize.get_val(adj, :protocol))
        level_or_area = to_string(Normalize.get_val(adj, :level_or_area) || "")
        if_name = to_string(Normalize.get_val(adj, :interface_name) || "")
        neighbor_id = to_string(Normalize.get_val(adj, :neighbor_id) || "")
        new_state = Normalize.normalize_state(Normalize.get_val(adj, :state))
        source = Normalize.normalize_source(Normalize.get_val(adj, :source))
        key = {protocol, level_or_area, if_name, neighbor_id}
        {old_state, prior_observed_at} = Map.get(prior_states, key, {nil, nil})

        cond do
          is_nil(protocol) or neighbor_id == "" ->
            {:cont, :ok}

          Normalize.stale_observation?(prior_observed_at, observed_at) ->
            {:cont, :ok}

          true ->
            observed_uptime =
              if new_state in ["up", "full"],
                do: Normalize.get_opt_int(adj, :uptime_seconds),
                else: 0

            params = [
              device_uid,
              protocol,
              level_or_area,
              if_name,
              neighbor_id,
              Normalize.get_val(adj, :neighbor_ip),
              Normalize.get_val(adj, :neighbor_system_name),
              new_state,
              observed_uptime,
              Normalize.get_val(adj, :metric),
              source,
              observed_at,
              observed_at,
              Normalize.get_map(adj, :metadata),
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
                           "neighbor_ip" => Normalize.get_val(adj, :neighbor_ip),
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

  def ingest_bfd(_repo, _device_uid, _observed_at, _now, [], _opts), do: :ok

  def ingest_bfd(repo, device_uid, observed_at, now, sessions, opts) do
    Normalize.run_in_tx(repo, fn ->
      {prior_by_key, prior_by_disc} = fetch_prior_bfd_states(repo, device_uid)
      pub_opts = Normalize.publish_opts(opts)

      flap_opts =
        Keyword.merge(
          [repo: repo, now: observed_at],
          Keyword.take(opts, [:persist_bfd_state, :flap_threshold_1h])
        )

      sql = """
      INSERT INTO platform.routing_bfd_sessions (
        id, device_uid, vrf, local_ip, remote_ip, interface_name,
        local_disc, remote_disc, state, diagnostic,
        min_tx_ms, min_rx_ms, detect_multiplier,
        flaps_1h, flaps_24h, is_flapping, source,
        last_transition_at, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (
        uuidv7(), $1, $2, $3, $4, $5,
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
        vrf = to_string(Normalize.get_val(sess, :vrf) || "default")
        raw_local_ip = to_string(Normalize.get_val(sess, :local_ip) || "")
        raw_remote_ip = to_string(Normalize.get_val(sess, :remote_ip) || "")
        raw_if_name = to_string(Normalize.get_val(sess, :interface_name) || "")
        local_disc = Normalize.get_opt_int(sess, :local_disc)
        remote_disc = Normalize.get_opt_int(sess, :remote_disc)

        {local_ip, remote_ip, if_name} =
          resolve_bfd_identity(
            vrf,
            raw_local_ip,
            raw_remote_ip,
            raw_if_name,
            local_disc,
            prior_by_disc
          )

        new_state = Normalize.normalize_state(Normalize.get_val(sess, :state))
        source = Normalize.normalize_source(Normalize.get_val(sess, :source))
        key = {vrf, local_ip, remote_ip, if_name}
        {old_state, prior_observed_at} = Map.get(prior_by_key, key, {nil, nil})

        cond do
          not Normalize.valid_ip?(local_ip) or not Normalize.valid_ip?(remote_ip) ->
            {:cont, :ok}

          Normalize.stale_observation?(prior_observed_at, observed_at) ->
            {:cont, :ok}

          true ->
            transitioned? = old_state != nil and old_state != new_state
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
              Normalize.get_val(sess, :diagnostic),
              Normalize.get_val(sess, :min_tx_ms),
              Normalize.get_val(sess, :min_rx_ms),
              Normalize.get_val(sess, :detect_multiplier),
              source,
              transition_at,
              observed_at,
              Normalize.get_map(sess, :metadata),
              now
            ]

            case repo.query(sql, params) do
              {:ok, %{num_rows: n}} when is_integer(n) and n > 0 ->
                transition = %{
                  "device_uid" => device_uid,
                  "vrf" => vrf,
                  "local_ip" => local_ip,
                  "remote_ip" => remote_ip,
                  "interface_name" => if_name,
                  "old_state" => old_state || new_state,
                  "new_state" => new_state,
                  "transitioned" => transitioned?,
                  "observed_at" => DateTime.to_iso8601(observed_at)
                }

                with {:ok, flap_summary} <-
                       BfdFlapTracker.record_transition(transition, flap_opts),
                     :ok <-
                       TelemetryPublisher.publish_bfd_transition(
                         Map.merge(transition, %{
                           "flaps_1h" => flap_summary.flaps_1h,
                           "flaps_24h" => flap_summary.flaps_24h,
                           "is_flapping" => flap_summary.is_flapping
                         }),
                         pub_opts
                       ) do
                  {:cont, :ok}
                else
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
            {{proto, area, if_name, nbr_id}, {state, Normalize.parse_timestamp(obs_at)}}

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
                {state, Normalize.parse_timestamp(obs_at)}
              )

            next_disc =
              if is_integer(local_disc) and local_disc > 0 do
                identity = {local_ip, remote_ip, if_name}

                by_disc
                |> put_unambiguous_disc({vrf, if_name, local_disc}, identity)
                |> put_unambiguous_disc({vrf, local_disc}, identity)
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

  defp put_unambiguous_disc(map, key, identity) do
    case Map.fetch(map, key) do
      :error -> Map.put(map, key, identity)
      {:ok, ^identity} -> map
      {:ok, _other} -> Map.put(map, key, :ambiguous)
    end
  end

  defp resolve_bfd_identity(vrf, local_ip, remote_ip, if_name, local_disc, prior_by_disc)
       when (local_ip == "" or remote_ip == "") and is_integer(local_disc) and local_disc > 0 do
    candidate =
      case Map.get(prior_by_disc, {vrf, if_name, local_disc}) do
        {_, _, _} = hit ->
          hit

        :ambiguous ->
          nil

        nil ->
          case Map.get(prior_by_disc, {vrf, local_disc}) do
            {_, _, _} = hit -> hit
            _ -> nil
          end
      end

    case candidate do
      {resolved_local, resolved_remote, resolved_if} ->
        {if(local_ip == "", do: resolved_local, else: local_ip),
         if(remote_ip == "", do: resolved_remote, else: remote_ip),
         if(if_name == "", do: resolved_if, else: if_name)}

      nil ->
        {local_ip, remote_ip, if_name}
    end
  end

  defp resolve_bfd_identity(_vrf, local_ip, remote_ip, if_name, _local_disc, _prior_by_disc) do
    {local_ip, remote_ip, if_name}
  end
end
