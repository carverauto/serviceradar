defmodule ServiceRadar.NetworkDiscovery.BmpSessions.Projector do
  @moduledoc """
  Projects BMP router connection lifecycle events (`arancini.routers.>`) and
  BGP peer session events (`arancini.peers.>`) into CNPG current-state tables
  (`platform.bmp_router_connections` and `platform.bmp_peer_sessions`).

  ## Connection-based confidence rules

  - A `connected` message carrying a new `connection_id` for a router marks every
    session of that router from other connections as `confidence = "unknown"`
    (preserving their last reported `state`) and makes the new id current.
  - A `connected` or `heartbeat` message repeating the router's current
    `connection_id` while `"connected"` refreshes `last_seen_at` and changes no
    sessions.
  - When liveness lapses, the router transitions to `"lapsed"` and its sessions
    become `confidence = "unknown"`. When non-stale liveness resumes on that
    same `connection_id`, the router returns to `"connected"` and sessions from
    that `connection_id` return to `"live"`.
  - A `disconnected` message for the router's current `connection_id` sets the
    connection state to `"disconnected"` and marks all of the router's sessions
    as `confidence = "unknown"`, preserving their last reported `state`.
  - Any router or peer event whose `connection_id` is not the router's current
    connection is discarded (unless JetStream `stream_seq` proves the peer event
    belongs to a newer connection whose `connected` message on the separate
    router consumer has not been applied yet).
  - A session becomes `confidence = "live"` on a Peer Up or transition carrying
    the router's current active `connection_id`, or when a lapsed connection
    resumes on that same `connection_id`.
  - After commit, any change that adds the first session behind a
    `(device_uid, interface_uid, peer_asn)` egress edge or retires the last one
    triggers `EgressStitch` reconciliation for that device.
  """

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.NetworkDiscovery.BmpSessions.PeerSession
  alias ServiceRadar.NetworkDiscovery.BmpSessions.RouterConnection
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressStitch
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.Store
  alias ServiceRadar.NetworkDiscovery.TopologyProjectionWorker
  alias ServiceRadar.Observability.AdvisoryLocks
  alias ServiceRadar.Repo
  alias ServiceRadar.Routing.BgpPrecedence
  alias ServiceRadar.SweepJobs.ObanSupport

  @default_liveness_timeout_seconds 120
  @default_retirement_days 7
  @lock_namespace "serviceradar:bmp-router:"

  @type router_event :: %{
          required(:router_ip) => String.t(),
          required(:connection_id) => String.t(),
          required(:event) => String.t(),
          required(:timestamp) => DateTime.t(),
          required(:stream_seq) => integer() | nil,
          optional(:received_at) => DateTime.t() | nil
        }

  @type peer_event :: %{
          required(:router_ip) => String.t(),
          required(:peer_type) => integer(),
          required(:peer_distinguisher) => String.t(),
          required(:peer_ip) => String.t(),
          required(:peer_asn) => integer(),
          required(:peer_bgp_id) => String.t() | nil,
          required(:local_asn) => integer() | nil,
          required(:state) => String.t(),
          required(:reason_code) => integer() | nil,
          required(:reason) => String.t() | nil,
          required(:timestamp) => DateTime.t(),
          required(:connection_id) => String.t(),
          required(:stream_seq) => integer() | nil,
          optional(:received_at) => DateTime.t() | nil
        }

  @type router_decision ::
          :new_connection | :refresh_liveness | :resume_liveness | :disconnect | :discard

  @type peer_decision ::
          :accept
          | :accept_and_resume_connection
          | :accept_and_seed_connection
          | :accept_and_advance_connection
          | :discard

  @doc """
  Pure decision function for a normalized router connection event against the
  router's current `RouterConnection` row (or `nil` if unseen).
  """
  @spec decide_router_event(RouterConnection.t() | nil, router_event()) :: router_decision()
  def decide_router_event(current, %{event: "connected"} = event) do
    cond do
      is_nil(current) ->
        :new_connection

      current.connection_id == event.connection_id ->
        same_connection_liveness_decision(current, event)

      stale_stream_seq?(current, event) ->
        :discard

      true ->
        :new_connection
    end
  end

  def decide_router_event(current, %{event: "heartbeat"} = event) do
    if current != nil and current.connection_id == event.connection_id do
      same_connection_liveness_decision(current, event)
    else
      :discard
    end
  end

  def decide_router_event(current, %{event: "disconnected"} = event) do
    if current != nil and current.connection_id == event.connection_id and
         current.state in ["connected", "lapsed"] do
      :disconnect
    else
      :discard
    end
  end

  def decide_router_event(_current, _event), do: :discard

  defp same_connection_liveness_decision(%RouterConnection{state: "connected"} = current, event) do
    if stale_stream_seq?(current, event), do: :discard, else: :refresh_liveness
  end

  defp same_connection_liveness_decision(%RouterConnection{state: "lapsed"} = current, event) do
    if stale_stream_seq?(current, event), do: :discard, else: :resume_liveness
  end

  defp same_connection_liveness_decision(_current, _event), do: :discard

  @doc """
  Pure decision function for a normalized peer notification event against the
  router's current `RouterConnection` row (or `nil` if unseen).
  """
  @spec decide_peer_event(RouterConnection.t() | nil, peer_event()) :: peer_decision()
  def decide_peer_event(nil, _event), do: :accept_and_seed_connection

  def decide_peer_event(%RouterConnection{} = current, event) do
    cond do
      current.connection_id == event.connection_id and current.state == "connected" ->
        :accept

      current.connection_id == event.connection_id and current.state == "lapsed" and
          not stale_stream_seq?(current, event) ->
        :accept_and_resume_connection

      current.connection_id == event.connection_id ->
        :discard

      newer_stream_seq?(current, event) ->
        :accept_and_advance_connection

      true ->
        :discard
    end
  end

  @doc """
  Parses and normalizes a raw router connection payload map into a `router_event`.
  """
  @spec parse_router_event(map(), keyword()) :: {:ok, router_event()} | {:error, :invalid_event}
  def parse_router_event(payload, opts \\ []) when is_map(payload) and is_list(opts) do
    router_ip = Joiner.canonical_ip(payload["router_addr"] || payload["router_ip"])
    connection_id = non_blank_string(payload["connection_id"])
    event = normalize_router_event_kind(payload["event"], payload["state"])

    if is_binary(router_ip) and is_binary(connection_id) and event != nil do
      {:ok,
       %{
         router_ip: router_ip,
         connection_id: connection_id,
         event: event,
         timestamp: parse_timestamp(payload["timestamp"], opts),
         stream_seq: Keyword.get(opts, :stream_seq),
         received_at: parse_optional_datetime(Keyword.get(opts, :received_at))
       }}
    else
      {:error, :invalid_event}
    end
  end

  @doc """
  Parses and normalizes a raw peer notification payload map into a `peer_event`.
  """
  @spec parse_peer_event(map(), keyword()) :: {:ok, peer_event()} | {:error, :invalid_event}
  def parse_peer_event(payload, opts \\ []) when is_map(payload) and is_list(opts) do
    router_ip = Joiner.canonical_ip(payload["router_addr"] || payload["router_ip"])
    peer_ip = Joiner.canonical_ip(payload["peer_addr"] || payload["peer_ip"])
    peer_asn = parse_int(payload["peer_asn"])
    connection_id = non_blank_string(payload["connection_id"])
    state = normalize_peer_state(payload["state"])

    with {:ok, peer_type} <- normalize_peer_type(payload["peer_type"]),
         true <-
           is_binary(router_ip) and is_binary(peer_ip) and is_integer(peer_asn) and
             is_binary(connection_id) and state != nil do
      {:ok,
       %{
         router_ip: router_ip,
         peer_type: peer_type,
         peer_distinguisher: normalize_distinguisher(payload["peer_distinguisher"]),
         peer_ip: peer_ip,
         peer_asn: peer_asn,
         peer_bgp_id: non_blank_string(payload["peer_bgp_id"]),
         local_asn: parse_int(payload["local_asn"]),
         state: state,
         reason_code: parse_int(payload["reason_code"]),
         reason: non_blank_string(payload["reason"]),
         timestamp: parse_timestamp(payload["timestamp"], opts),
         connection_id: connection_id,
         stream_seq: Keyword.get(opts, :stream_seq),
         received_at: parse_optional_datetime(Keyword.get(opts, :received_at))
       }}
    else
      _ ->
        {:error, :invalid_event}
    end
  end

  @doc """
  Applies a batch of normalized router connection events to CNPG.
  """
  @spec project_router_events([router_event()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def project_router_events(events, opts \\ [])
  def project_router_events([], _opts), do: {:ok, 0}

  def project_router_events(events, opts) when is_list(events) and is_list(opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    Repo.transaction(fn ->
      lock_routers(Enum.map(events, & &1.router_ip))

      Enum.reduce(events, 0, fn event, applied ->
        if apply_router_event_in_tx(event, now), do: applied + 1, else: applied
      end)
    end)
  end

  @doc """
  Applies a batch of normalized peer notification events to CNPG and triggers
  egress stitch reconciliation after commit for any device that gained its first
  session behind a `(device_uid, interface_uid, peer_asn)` edge or retired the
  last one.
  """
  @spec project_peer_events([peer_event()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def project_peer_events(events, opts \\ [])
  def project_peer_events([], _opts), do: {:ok, 0}

  def project_peer_events(events, opts) when is_list(events) and is_list(opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    result =
      Repo.transaction(fn ->
        lock_routers(Enum.map(events, & &1.router_ip))

        {applied, devices, _join_cache} =
          Enum.reduce(events, {0, MapSet.new(), %{}}, fn event, {applied, devices, join_cache} ->
            case apply_peer_event_in_tx(event, now, join_cache, opts) do
              {:applied, reconciled_devices, next_cache} ->
                next_devices = Enum.reduce(reconciled_devices, devices, &MapSet.put(&2, &1))
                {applied + 1, next_devices, next_cache}

              {:discarded, next_cache} ->
                {applied, devices, next_cache}
            end
          end)

        {applied, MapSet.to_list(devices)}
      end)

    case result do
      {:ok, {applied, devices}} ->
        dispatch_egress_reconciles(devices, opts)
        {:ok, applied}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Marks sessions `confidence = "unknown"` and transitions router state to
  `"lapsed"` for any connected router whose `last_seen_at` has lapsed beyond
  the liveness timeout.
  """
  @spec lapse_stale_connections(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def lapse_stale_connections(opts \\ []) when is_list(opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    timeout_s = Keyword.get(opts, :liveness_timeout_seconds) || liveness_timeout_seconds()
    cutoff = DateTime.shift(now, second: -timeout_s)

    Repo.transaction(fn ->
      stale_routers =
        Repo.all(
          from(c in RouterConnection,
            where: c.state == "connected" and c.last_seen_at < ^cutoff,
            select: c.router_ip,
            order_by: [asc: c.router_ip]
          )
        )

      lock_routers(stale_routers)

      Enum.reduce(stale_routers, 0, fn router_ip, count ->
        {lapsed_routers, _} =
          Repo.update_all(
            from(c in RouterConnection,
              where:
                c.router_ip == ^router_ip and c.state == "connected" and
                  c.last_seen_at < ^cutoff
            ),
            set: [state: "lapsed", updated_at: now]
          )

        if lapsed_routers > 0 do
          {updated, _} = mark_router_sessions_unknown(router_ip, nil, now, now)
          count + updated
        else
          count
        end
      end)
    end)
  end

  @doc """
  Retires BMP peer session records that have been continuously `down` or
  `unknown` for at least 7 days (`unknown_or_down_since <= cutoff`), and
  triggers egress stitch reconciliation after commit for any device whose last
  session behind an `(interface_uid, peer_asn)` edge was retired.
  """
  @spec retire_expired_sessions(keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def retire_expired_sessions(opts \\ []) when is_list(opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    retention_days = Keyword.get(opts, :retirement_days, @default_retirement_days)
    cutoff = DateTime.shift(now, day: -retention_days)

    result =
      Repo.transaction(fn ->
        expired_routers =
          Repo.all(
            from(s in PeerSession,
              where:
                not is_nil(s.unknown_or_down_since) and
                  s.unknown_or_down_since <= ^cutoff and
                  (s.state == "down" or s.confidence == "unknown"),
              distinct: true,
              select: s.router_ip,
              order_by: [asc: s.router_ip]
            )
          )

        if expired_routers == [] do
          {0, []}
        else
          lock_routers(expired_routers)

          {count, deleted_rows} =
            Repo.delete_all(
              from(s in PeerSession,
                where:
                  s.router_ip in ^expired_routers and
                    not is_nil(s.unknown_or_down_since) and
                    s.unknown_or_down_since <= ^cutoff and
                    (s.state == "down" or s.confidence == "unknown"),
                select:
                  {s.device_uid, s.interface_uid, s.peer_asn, s.router_ip, s.peer_distinguisher,
                   s.peer_ip}
              )
            )

          reconcile_bmp_canonical_peers(
            Enum.map(deleted_rows, fn {dev, _if_uid, _asn, router_ip, rd, peer_ip} ->
              {dev, router_ip, rd, peer_ip}
            end),
            now
          )

          devices =
            deleted_rows
            |> Enum.map(fn {dev, if_uid, asn, _router_ip, _rd, _peer_ip} ->
              {dev, if_uid, asn}
            end)
            |> devices_with_retired_edges()

          {count, devices}
        end
      end)

    case result do
      {:ok, {count, devices}} ->
        dispatch_egress_reconciles(devices, opts)
        {:ok, count}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Retires BMP peer session records whose joined `ocsf_devices` row is
  soft-deleted (excluding merge tombstones) or missing.
  """
  @spec retire_sessions_for_deleted_devices(keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def retire_sessions_for_deleted_devices(opts \\ []) when is_list(opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    result =
      Repo.transaction(fn ->
        deleted_rows = delete_sessions_for_deleted_devices(now)
        devices = devices_with_retired_edges(deleted_rows)
        {length(deleted_rows), devices}
      end)

    case result do
      {:ok, {count, devices}} ->
        dispatch_egress_reconciles(devices, opts)
        {:ok, count}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Dispatches egress stitch reconciliation for `devices` after the enclosing
  transaction commits.
  """
  @spec dispatch_egress_reconciles([String.t()], keyword()) :: :ok
  def dispatch_egress_reconciles(devices, opts \\ [])
  def dispatch_egress_reconciles([], _opts), do: :ok

  def dispatch_egress_reconciles(devices, opts) when is_list(devices) and is_list(opts) do
    NotificationQueue.after_commit(fn ->
      Enum.each(devices, &dispatch_egress_reconcile(&1, opts))
    end)
  end

  # -- Transaction internals --

  @doc """
  Triggers egress stitch reconciliation for `device_id` using the same dispatch
  path as inventory changes (`TopologyProjectionWorker` when Oban is active,
  otherwise `EgressStitch.reconcile_device/1` when Dgraph is writable).
  """
  @spec dispatch_egress_reconcile(String.t(), keyword()) :: :ok
  def dispatch_egress_reconcile(device_id, opts \\ []) when is_binary(device_id) do
    case Keyword.get(opts, :reconcile_device_fun) do
      fun when is_function(fun, 1) ->
        _ = fun.(device_id)
        :ok

      nil ->
        cond do
          ObanSupport.available?() ->
            TopologyProjectionWorker.enqueue(:interfaces, [%{device_id: device_id}])

          Store.writable?() and Process.whereis(Repo) != nil ->
            Task.start(fn -> EgressStitch.reconcile_device(device_id) end)
            :ok

          true ->
            :ok
        end
    end
  rescue
    _ -> :ok
  end

  @doc """
  Configured router liveness timeout in seconds.
  """
  @spec liveness_timeout_seconds() :: pos_integer()
  def liveness_timeout_seconds do
    case Application.get_env(:serviceradar_core, :bmp_router_liveness_timeout_seconds) do
      val when is_integer(val) and val > 0 ->
        val

      _ ->
        case System.get_env("BMP_ROUTER_LIVENESS_TIMEOUT_SECONDS") do
          raw when is_binary(raw) ->
            case Integer.parse(String.trim(raw)) do
              {val, ""} when val > 0 -> val
              _ -> @default_liveness_timeout_seconds
            end

          _ ->
            @default_liveness_timeout_seconds
        end
    end
  end

  @doc false
  @spec lock_routers([String.t()]) :: :ok
  def lock_routers(router_ips) when is_list(router_ips) do
    router_ips
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{:exclusive, @lock_namespace <> &1})
    |> AdvisoryLocks.acquire_ordered!()
  end

  defp apply_router_event_in_tx(event, now) do
    current = Repo.get(RouterConnection, event.router_ip)
    seen_at = event_seen_at(event, now)

    case decide_router_event(current, event) do
      :new_connection ->
        upsert_router_connection(
          event.router_ip,
          event.connection_id,
          "connected",
          event.timestamp,
          seen_at,
          nil,
          max_stream_seq(current, event),
          now
        )

        mark_router_sessions_unknown(event.router_ip, event.connection_id, event.timestamp, now)
        true

      :refresh_liveness ->
        last_seen = max_datetime(current.last_seen_at, seen_at)

        Repo.update_all(from(c in RouterConnection, where: c.router_ip == ^event.router_ip),
          set: [
            last_seen_at: last_seen,
            last_stream_seq: max_stream_seq(current, event),
            updated_at: now
          ]
        )

        true

      :resume_liveness ->
        last_seen = max_datetime(current.last_seen_at, seen_at)

        Repo.update_all(from(c in RouterConnection, where: c.router_ip == ^event.router_ip),
          set: [
            state: "connected",
            last_seen_at: last_seen,
            last_stream_seq: max_stream_seq(current, event),
            updated_at: now
          ]
        )

        restore_lapsed_sessions(event.router_ip, event.connection_id, now)
        true

      :disconnect ->
        last_seen = max_datetime(current.last_seen_at, seen_at)

        Repo.update_all(from(c in RouterConnection, where: c.router_ip == ^event.router_ip),
          set: [
            state: "disconnected",
            last_seen_at: last_seen,
            disconnected_at: event.timestamp,
            last_stream_seq: max_stream_seq(current, event),
            updated_at: now
          ]
        )

        mark_router_sessions_unknown(event.router_ip, nil, event.timestamp, now)
        true

      :discard ->
        false
    end
  end

  defp apply_peer_event_in_tx(event, now, join_cache, opts) do
    current = Repo.get(RouterConnection, event.router_ip)
    seen_at = event_seen_at(event, now)

    case decide_peer_event(current, event) do
      :discard ->
        {:discarded, join_cache}

      :accept ->
        bump_connection_liveness(current, event, seen_at, now)
        apply_peer_upsert(event, now, join_cache, opts)

      :accept_and_resume_connection ->
        last_seen = max_datetime(current.last_seen_at, seen_at)

        Repo.update_all(from(c in RouterConnection, where: c.router_ip == ^event.router_ip),
          set: [
            state: "connected",
            last_seen_at: last_seen,
            last_stream_seq: max_stream_seq(current, event),
            updated_at: now
          ]
        )

        restore_lapsed_sessions(event.router_ip, event.connection_id, now)
        apply_peer_upsert(event, now, join_cache, opts)

      :accept_and_seed_connection ->
        upsert_router_connection(
          event.router_ip,
          event.connection_id,
          "connected",
          event.timestamp,
          seen_at,
          nil,
          event.stream_seq,
          now
        )

        apply_peer_upsert(event, now, join_cache, opts)

      :accept_and_advance_connection ->
        upsert_router_connection(
          event.router_ip,
          event.connection_id,
          "connected",
          event.timestamp,
          seen_at,
          nil,
          max_stream_seq(current, event),
          now
        )

        mark_router_sessions_unknown(event.router_ip, event.connection_id, event.timestamp, now)
        apply_peer_upsert(event, now, join_cache, opts)
    end
  end

  defp apply_peer_upsert(event, now, join_cache, opts) do
    {join, next_cache} = resolve_peer_join(event.router_ip, event.peer_ip, join_cache)

    case upsert_peer_session(event, join, now, opts) do
      {:applied, devices} -> {:applied, devices, next_cache}
      :discarded -> {:discarded, next_cache}
    end
  end

  defp resolve_peer_join(router_ip, peer_ip, join_cache) do
    {context, next_cache} =
      case Map.fetch(join_cache, router_ip) do
        {:ok, cached} ->
          {cached, join_cache}

        :error ->
          loaded = Joiner.load_router_join_context(router_ip)
          {loaded, Map.put(join_cache, router_ip, loaded)}
      end

    {Joiner.join_with_context(context, peer_ip), next_cache}
  end

  defp upsert_router_connection(
         router_ip,
         connection_id,
         state,
         connected_at,
         last_seen_at,
         disconnected_at,
         last_stream_seq,
         now
       ) do
    Repo.insert!(
      %RouterConnection{
        router_ip: router_ip,
        connection_id: connection_id,
        state: state,
        connected_at: connected_at,
        last_seen_at: last_seen_at,
        disconnected_at: disconnected_at,
        last_stream_seq: last_stream_seq,
        updated_at: now
      },
      on_conflict: [
        set: [
          connection_id: connection_id,
          state: state,
          connected_at: connected_at,
          last_seen_at: last_seen_at,
          disconnected_at: disconnected_at,
          last_stream_seq: last_stream_seq,
          updated_at: now
        ]
      ],
      conflict_target: [:router_ip]
    )
  end

  defp bump_connection_liveness(current, event, seen_at, now) do
    if not stale_stream_seq?(current, event) do
      last_seen = max_datetime(current.last_seen_at, seen_at)
      next_seq = max_stream_seq(current, event)

      if last_seen != current.last_seen_at or next_seq != current.last_stream_seq do
        Repo.update_all(from(c in RouterConnection, where: c.router_ip == ^event.router_ip),
          set: [last_seen_at: last_seen, last_stream_seq: next_seq, updated_at: now]
        )
      end
    end
  end

  defp restore_lapsed_sessions(router_ip, connection_id, now) do
    {count, restored_rows} =
      Repo.update_all(
        from(s in PeerSession,
          where:
            s.router_ip == ^router_ip and
              s.connection_id == ^connection_id and
              s.confidence == "unknown",
          update: [
            set: [
              confidence: "live",
              unknown_or_down_since:
                fragment(
                  "CASE WHEN ? = 'up' THEN NULL ELSE ? END",
                  s.state,
                  s.unknown_or_down_since
                ),
              updated_at: ^now
            ]
          ],
          select: {s.device_uid, s.router_ip, s.peer_distinguisher, s.peer_ip}
        ),
        []
      )

    reconcile_bmp_canonical_peers(restored_rows, now)
    {count, restored_rows}
  end

  defp mark_router_sessions_unknown(router_ip, keep_connection_id, since_ts, now) do
    base =
      from(s in PeerSession,
        where: s.router_ip == ^router_ip
      )

    query =
      if is_binary(keep_connection_id) do
        from(s in base, where: s.connection_id != ^keep_connection_id)
      else
        base
      end

    {count, updated_rows} =
      Repo.update_all(
        from(s in query,
          update: [
            set: [
              confidence: "unknown",
              unknown_or_down_since:
                fragment("COALESCE(?, ?)", s.unknown_or_down_since, ^since_ts),
              updated_at: ^now
            ]
          ],
          select: {s.device_uid, s.router_ip, s.peer_distinguisher, s.peer_ip}
        ),
        []
      )

    reconcile_bmp_canonical_peers(updated_rows, now)
    {count, updated_rows}
  end

  defp reconcile_bmp_canonical_peers([], _now), do: :ok

  defp reconcile_bmp_canonical_peers(rows, now) when is_list(rows) do
    identities =
      Enum.map(rows, fn {device_uid, router_ip, peer_distinguisher, peer_ip} ->
        {
          canonical_bmp_device_uid(device_uid, router_ip),
          BgpPrecedence.bmp_vrf(peer_distinguisher),
          peer_ip
        }
      end)

    case BgpPrecedence.reconcile_bmp_identities(identities, repo: Repo, now: now) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp canonical_bmp_device_uid(device_uid, _router_ip)
       when is_binary(device_uid) and device_uid != "", do: device_uid

  defp canonical_bmp_device_uid(_device_uid, router_ip), do: router_ip

  defp upsert_peer_session(event, join, now, opts) do
    prior_session = fetch_prior_session(event)
    previous_edge = prior_session && prior_session.edge
    new_edge = edge_tuple(join.device_uid, join.interface_uid, event.peer_asn)

    new_edge_existed_before? =
      new_edge != nil and edge_present?(join.device_uid, join.interface_uid, event.peer_asn)

    unknown_or_down_since =
      if event.state == "up", do: nil, else: event.timestamp

    # On conflict:
    # - Peer Up (state == "up", confidence == "live") clears unknown_or_down_since to NULL.
    # - Peer Down preserves an existing unknown_or_down_since so the continuous 7-day
    #   retirement clock is never reset by repeated down/unknown transitions.
    %{num_rows: num_rows} =
      Repo.query!(
        """
        INSERT INTO platform.bmp_peer_sessions (
          id,
          router_ip,
          peer_type,
          peer_distinguisher,
          peer_ip,
          peer_asn,
          peer_bgp_id,
          local_asn,
          state,
          confidence,
          last_transition_at,
          last_reason_code,
          last_reason,
          connection_id,
          last_stream_seq,
          unknown_or_down_since,
          device_uid,
          interface_uid,
          interface_join_status,
          interface_join_candidates,
          inserted_at,
          updated_at
        )
        VALUES (
          uuidv7(),
          $1, $2, $3, $4, $5, $6, $7, $8, 'live',
          $9, $10, $11, $12, $13, $14, $15, $16, $17, $18, $19, $19
        )
        ON CONFLICT (router_ip, peer_type, peer_distinguisher, peer_ip, peer_asn)
        DO UPDATE SET
          peer_bgp_id = COALESCE(EXCLUDED.peer_bgp_id, platform.bmp_peer_sessions.peer_bgp_id),
          local_asn = COALESCE(EXCLUDED.local_asn, platform.bmp_peer_sessions.local_asn),
          state = EXCLUDED.state,
          confidence = 'live',
          last_transition_at = EXCLUDED.last_transition_at,
          last_reason_code = EXCLUDED.last_reason_code,
          last_reason = EXCLUDED.last_reason,
          connection_id = EXCLUDED.connection_id,
          last_stream_seq = EXCLUDED.last_stream_seq,
          unknown_or_down_since = CASE
            WHEN EXCLUDED.state = 'up' THEN NULL
            ELSE COALESCE(platform.bmp_peer_sessions.unknown_or_down_since, EXCLUDED.unknown_or_down_since)
          END,
          device_uid = EXCLUDED.device_uid,
          interface_uid = EXCLUDED.interface_uid,
          interface_join_status = EXCLUDED.interface_join_status,
          interface_join_candidates = EXCLUDED.interface_join_candidates,
          updated_at = EXCLUDED.updated_at
        WHERE EXCLUDED.connection_id <> platform.bmp_peer_sessions.connection_id
           OR (
             EXCLUDED.last_stream_seq IS NOT NULL
             AND platform.bmp_peer_sessions.last_stream_seq IS NOT NULL
             AND EXCLUDED.last_stream_seq >= platform.bmp_peer_sessions.last_stream_seq
           )
           OR (
             (EXCLUDED.last_stream_seq IS NULL OR platform.bmp_peer_sessions.last_stream_seq IS NULL)
             AND EXCLUDED.last_transition_at >= platform.bmp_peer_sessions.last_transition_at
           )
        """,
        [
          event.router_ip,
          event.peer_type,
          event.peer_distinguisher,
          event.peer_ip,
          event.peer_asn,
          event.peer_bgp_id,
          event.local_asn,
          event.state,
          event.timestamp,
          event.reason_code,
          event.reason,
          event.connection_id,
          event.stream_seq,
          unknown_or_down_since,
          join.device_uid,
          join.interface_uid,
          join.interface_join_status,
          join.interface_join_candidates,
          now
        ]
      )

    if num_rows == 0 do
      :discarded
    else
      case project_canonical_bgp_peer(event, join, now, opts) do
        :ok ->
          maybe_reconcile_previous_canonical_peer(prior_session, event, join, now)

          devices =
            []
            |> maybe_add_new_edge_device(new_edge, new_edge_existed_before?)
            |> maybe_add_retired_edge_device(previous_edge, new_edge)
            |> Enum.uniq()

          {:applied, devices}

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end
  end

  defp maybe_reconcile_previous_canonical_peer(nil, _event, _join, _now), do: :ok

  defp maybe_reconcile_previous_canonical_peer(%{device_uid: prev_device_uid}, event, join, now) do
    prev_canonical = canonical_bmp_device_uid(prev_device_uid, event.router_ip)
    new_canonical = canonical_bmp_device_uid(join.device_uid, event.router_ip)

    if prev_canonical == new_canonical do
      :ok
    else
      reconcile_bmp_canonical_peers(
        [{prev_device_uid, event.router_ip, event.peer_distinguisher, event.peer_ip}],
        now
      )
    end
  end

  defp project_canonical_bgp_peer(event, join, now, opts) do
    device_uid = canonical_bmp_device_uid(join.device_uid, event.router_ip)
    vrf = BgpPrecedence.bmp_vrf(event.peer_distinguisher)
    pub_opts = Keyword.take(opts, [:publish, :in_transaction?, :enqueue, :after_publish])

    with {:ok, _} <-
           BgpPrecedence.project_bmp_session(
             %{
               device_uid: device_uid,
               router_ip: event.router_ip,
               peer_ip: event.peer_ip,
               peer_asn: event.peer_asn,
               local_asn: event.local_asn,
               peer_bgp_id: event.peer_bgp_id,
               peer_type: event.peer_type,
               peer_distinguisher: event.peer_distinguisher,
               vrf: vrf,
               state: event.state,
               reason: event.reason,
               connection_id: event.connection_id,
               timestamp: event.timestamp
             },
             now: now
           ) do
      ServiceRadar.Routing.TelemetryPublisher.publish_bgp_sample(
        %{
          "device_uid" => device_uid,
          "vrf" => vrf,
          "peer_ip" => event.peer_ip,
          "remote_asn" => event.peer_asn,
          "state" => if(event.state == "up", do: "established", else: event.state),
          "source" => "bmp",
          "observed_at" => DateTime.to_iso8601(event.timestamp || now)
        },
        pub_opts
      )
    end
  end

  defp fetch_prior_session(event) do
    case Repo.one(
           from(s in PeerSession,
             where:
               s.router_ip == ^event.router_ip and
                 s.peer_type == ^event.peer_type and
                 s.peer_distinguisher == ^event.peer_distinguisher and
                 s.peer_ip == ^event.peer_ip and
                 s.peer_asn == ^event.peer_asn,
             select: {s.device_uid, s.interface_uid, s.peer_asn}
           )
         ) do
      {device_uid, interface_uid, peer_asn} ->
        %{device_uid: device_uid, edge: edge_tuple(device_uid, interface_uid, peer_asn)}

      nil ->
        nil
    end
  end

  defp maybe_add_new_edge_device(devices, {device_uid, _interface_uid, _peer_asn}, false),
    do: [device_uid | devices]

  defp maybe_add_new_edge_device(devices, _new_edge, _existed?), do: devices

  defp maybe_add_retired_edge_device(devices, nil, _new_edge), do: devices
  defp maybe_add_retired_edge_device(devices, same, same), do: devices

  defp maybe_add_retired_edge_device(devices, {device_uid, interface_uid, peer_asn}, _new_edge) do
    if edge_present?(device_uid, interface_uid, peer_asn) do
      devices
    else
      [device_uid | devices]
    end
  end

  defp edge_tuple(device_uid, interface_uid, peer_asn)
       when is_binary(device_uid) and device_uid != "" and is_binary(interface_uid) and
              interface_uid != "" and
              is_integer(peer_asn) do
    {device_uid, interface_uid, peer_asn}
  end

  defp edge_tuple(_, _, _), do: nil

  defp delete_sessions_for_deleted_devices(now) do
    %{rows: router_rows} =
      Repo.query!(
        """
        SELECT DISTINCT s.router_ip
        FROM platform.bmp_peer_sessions AS s
        WHERE s.device_uid IS NOT NULL
          AND NOT EXISTS (
            SELECT 1
            FROM platform.ocsf_devices AS d
            WHERE d.uid = s.device_uid
              AND (d.deleted_at IS NULL OR d.deleted_reason = 'merged')
          )
        ORDER BY s.router_ip ASC
        """,
        []
      )

    router_ips = Enum.map(router_rows, fn [router_ip] -> router_ip end)

    if router_ips == [] do
      []
    else
      lock_routers(router_ips)

      %{rows: rows} =
        Repo.query!(
          """
          DELETE FROM platform.bmp_peer_sessions AS s
          WHERE s.router_ip = ANY($1)
            AND s.device_uid IS NOT NULL
            AND NOT EXISTS (
              SELECT 1
              FROM platform.ocsf_devices AS d
              WHERE d.uid = s.device_uid
                AND (d.deleted_at IS NULL OR d.deleted_reason = 'merged')
            )
          RETURNING s.device_uid, s.interface_uid, s.peer_asn, s.router_ip, s.peer_distinguisher, s.peer_ip
          """,
          [router_ips]
        )

      reconcile_bmp_canonical_peers(
        Enum.map(rows, fn [device_uid, _interface_uid, _peer_asn, router_ip, rd, peer_ip] ->
          {device_uid, router_ip, rd, peer_ip}
        end),
        now
      )

      Enum.map(rows, fn [device_uid, interface_uid, peer_asn, _router_ip, _rd, _peer_ip] ->
        {device_uid, interface_uid, peer_asn}
      end)
    end
  end

  defp devices_with_retired_edges(deleted_rows) do
    deleted_rows
    |> Enum.filter(fn {device_uid, interface_uid, peer_asn} ->
      is_binary(device_uid) and is_binary(interface_uid) and is_integer(peer_asn)
    end)
    |> Enum.uniq()
    |> Enum.reject(fn {device_uid, interface_uid, peer_asn} ->
      edge_present?(device_uid, interface_uid, peer_asn)
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
  end

  defp edge_present?(device_uid, interface_uid, peer_asn)
       when is_binary(device_uid) and device_uid != "" and is_binary(interface_uid) and
              interface_uid != "" and
              is_integer(peer_asn) do
    Repo.exists?(
      from(s in PeerSession,
        where:
          s.device_uid == ^device_uid and
            s.interface_uid == ^interface_uid and
            s.peer_asn == ^peer_asn
      )
    )
  end

  defp edge_present?(_, _, _), do: false

  defp stale_stream_seq?(%RouterConnection{last_stream_seq: cur}, %{stream_seq: seq})
       when is_integer(cur) and is_integer(seq), do: seq <= cur

  defp stale_stream_seq?(_, _), do: false

  defp newer_stream_seq?(%RouterConnection{last_stream_seq: cur}, %{stream_seq: seq})
       when is_integer(cur) and is_integer(seq), do: seq > cur

  defp newer_stream_seq?(_, _), do: false

  defp max_stream_seq(nil, %{stream_seq: seq}), do: seq

  defp max_stream_seq(%RouterConnection{last_stream_seq: cur}, %{stream_seq: seq}) do
    cond do
      is_integer(cur) and is_integer(seq) -> max(cur, seq)
      is_integer(seq) -> seq
      true -> cur
    end
  end

  defp event_seen_at(event, now) do
    case Map.get(event, :received_at) do
      %DateTime{} = dt -> dt
      _ -> now
    end
  end

  defp parse_optional_datetime(%DateTime{} = dt), do: dt
  defp parse_optional_datetime(_), do: nil

  defp max_datetime(a, b) do
    if DateTime.before?(a, b), do: b, else: a
  end

  defp normalize_router_event_kind(event, state) do
    case non_blank_string(event) do
      "connected" -> "connected"
      "heartbeat" -> "heartbeat"
      "disconnected" -> "disconnected"
      nil -> normalize_router_state_fallback(state)
      _ -> nil
    end
  end

  defp normalize_router_state_fallback(state) do
    case non_blank_string(state) do
      "connected" -> "connected"
      "disconnected" -> "disconnected"
      _ -> nil
    end
  end

  defp normalize_peer_state(state) do
    case non_blank_string(state) do
      "up" -> "up"
      "down" -> "down"
      "peer_up" -> "up"
      "peer_down" -> "down"
      _ -> nil
    end
  end

  defp normalize_peer_type(nil), do: {:ok, 0}
  defp normalize_peer_type(val) when is_integer(val) and val >= 0 and val <= 255, do: {:ok, val}

  defp normalize_peer_type(val) when is_binary(val) do
    case val |> String.trim() |> String.downcase() do
      "" ->
        {:ok, 0}

      "global" ->
        {:ok, 0}

      "rd" ->
        {:ok, 1}

      "local" ->
        {:ok, 2}

      "local_rib" ->
        {:ok, 3}

      raw ->
        case Integer.parse(raw) do
          {int, ""} when int >= 0 and int <= 255 -> {:ok, int}
          _ -> :error
        end
    end
  end

  defp normalize_peer_type(_), do: :error

  defp normalize_distinguisher(nil), do: ""

  defp normalize_distinguisher(val) when is_binary(val), do: String.trim(val)
  defp normalize_distinguisher(val) when is_integer(val), do: Integer.to_string(val)
  defp normalize_distinguisher(_), do: ""

  defp parse_timestamp(%DateTime{} = dt, _opts), do: dt

  defp parse_timestamp(value, opts) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> dt
      _ -> fallback_timestamp(opts)
    end
  end

  defp parse_timestamp(value, opts) when is_integer(value) do
    cond do
      value >= 1_000_000_000_000_000_000 -> DateTime.from_unix!(value, :nanosecond)
      value >= 1_000_000_000_000 -> DateTime.from_unix!(value, :millisecond)
      value > 0 -> DateTime.from_unix!(value, :second)
      true -> fallback_timestamp(opts)
    end
  rescue
    _ -> fallback_timestamp(opts)
  end

  defp parse_timestamp(_, opts), do: fallback_timestamp(opts)

  defp fallback_timestamp(opts) do
    Keyword.get(opts, :received_at) || DateTime.utc_now()
  end

  defp parse_int(val) when is_integer(val), do: val

  defp parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int(_), do: nil

  defp non_blank_string(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank_string(_), do: nil
end
