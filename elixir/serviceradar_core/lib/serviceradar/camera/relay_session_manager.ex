defmodule ServiceRadar.Camera.RelaySessionManager do
  @moduledoc """
  Opens and closes one durable camera/profile relay shared by independent consumers.

  Reservation commits before the agent command is sent. Viewer disconnects and
  idle timeouts close only when no current consumer lease remains. Explicit
  operator stops can use `force: true` to invalidate all consumers.

  When several pre-existing relays are still live, an authenticated active
  session can be reserved exactly, without adopting the profile or retiring a
  different owner. Any other ambiguous relay keeps the adoption refusal. A
  non-force close still waits while that session has viewers or the profile
  epoch has an unexpired consumer.

  Opening a relay of a retired camera source is refused with
  `{:error, :camera_retired}`. Opening a relay of a source whose
  `availability_status` is `"offline"`, `"unavailable"`, or `"disabled"` is
  refused with `{:error, {:camera_unavailable, status}}` before reserving a
  relay or dispatching an agent command.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Access
  alias ServiceRadar.Camera.IngestOwnership
  alias ServiceRadar.Camera.RelayHealthEventRouter
  alias ServiceRadar.Camera.RelayOwnership
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadar.Camera.RelaySessionLifecycle
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Edge.AgentCommandBus

  @unavailable_statuses ["offline", "unavailable", "disabled"]

  def request_open(camera_source_id, stream_profile_id, opts \\ []) do
    requester = resolve_requester(opts)
    read_opts = Keyword.put(read_ash_opts(opts, requester), :not_found_error?, false)
    write_opts = write_ash_opts(resolve_write_actor(opts))

    with :ok <- authorize_requester(requester),
         {:ok, %Source{} = source} <- Source.get_by_id(camera_source_id, read_opts),
         :ok <- refuse_retired(source),
         :ok <- refuse_unavailable(source),
         {:ok, %StreamProfile{}} <-
           StreamProfile.get_for_relay(stream_profile_id, camera_source_id, read_opts),
         :ok <- validate_source_assignment(source),
         {:ok, source} <- resolve_current_source_gateway(source, opts, write_opts),
         {:ok, plan} <-
           RelayOwnership.reserve_open(
             source,
             stream_profile_id,
             %{
               camera_source_id: source.id,
               stream_profile_id: stream_profile_id,
               agent_id: source.assigned_agent_id,
               gateway_id: source.assigned_gateway_id,
               requested_by: requested_by_id(requester)
             },
             write_opts
           ) do
      case plan do
        {:reuse, session} ->
          open_result(:reuse, session, opts)

        {:new, session} ->
          with {:ok, persisted} <- dispatch_reserved_session(session, requester, opts, write_opts),
               {:ok, loaded} <- RelaySession.get_by_id(persisted.id, read_opts),
               do: open_result(:new, loaded, opts)
      end
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp open_result(origin, session, opts) do
    if Keyword.get(opts, :return_origin?, false),
      do: {:ok, {origin, session}},
      else: {:ok, session}
  end

  def open_session(source_id, profile_id, opts \\ []),
    do: request_open(source_id, profile_id, opts)

  def request_close(session_or_id, opts \\ []) do
    requester = resolve_requester(opts)
    write_opts = write_ash_opts(resolve_write_actor(opts))
    reason = Keyword.get(opts, :reason, "viewer disconnected")

    with {:ok, id} <- session_id(session_or_id),
         {:ok, %RelaySession{}} <-
           RelaySession.get_by_id(
             id,
             Keyword.put(read_ash_opts(opts, requester), :not_found_error?, false)
           ),
         {:ok, plan} <-
           RelayOwnership.with_session(
             id,
             fn owner, session ->
               reserve_close(owner, session, reason, opts, write_opts)
             end,
             write_opts
           ) do
      case plan do
        {:retain, session} -> {:ok, session}
        {:close, session} -> dispatch_reserved_close(session, reason, requester, opts, write_opts)
      end
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def close_session(session, opts \\ []), do: request_close(session, opts)

  @doc """
  Queries the saved stop operation on its original agent and source incarnation.

  The fresh query command and its response are retained by the command ledger.
  This does not change relay ownership or interpret completion as retirement.
  Expired or process-lost observations remain unknown.
  """
  def reconcile_close(session_or_id, opts \\ []),
    do: reconcile_operation(session_or_id, :close, opts)

  @doc "Queries historical startup without replaying the open or changing ownership."
  def reconcile_open(session_or_id, opts \\ []),
    do: reconcile_operation(session_or_id, :open, opts)

  defp reconcile_operation(session_or_id, operation, opts) do
    requester = resolve_requester(opts)
    read_opts = Keyword.put(read_ash_opts(opts, requester), :not_found_error?, false)

    with :ok <- authorize_requester(requester),
         {:ok, id} <- session_id(session_or_id),
         {:ok, %RelaySession{} = session} <- RelaySession.get_by_id(id, read_opts),
         :ok <- require_operation_identity(session, operation) do
      dispatch_reconciliation(
        operation,
        session.agent_id,
        %{
          operation_id: operation_id(session, operation),
          relay_session_id: session.id,
          source_incarnation_id: session.source_incarnation_id
        },
        opts |> dispatch_opts(requester, session.gateway_id) |> Keyword.delete(:command_id)
      )
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  @doc """
  Reads a retained reconciliation query without sending another agent command.

  Session authorization and saved target identities constrain the ledger read.
  `query_status` describes delivery; `observation` is present only for a completed,
  correlated query. Even a completed local stop is not qualified retirement proof.
  Missing or cleaned-up commands return `:not_found`, never inferred completion.
  """
  def close_observation(session_or_id, query_id, opts \\ []),
    do: operation_observation(session_or_id, query_id, :close, opts)

  @doc "Reads a retained open query; startup success is not current liveness or retirement proof."
  def open_observation(session_or_id, query_id, opts \\ []),
    do: operation_observation(session_or_id, query_id, :open, opts)

  defp operation_observation(session_or_id, query_id, operation, opts) do
    requester = resolve_requester(opts)
    read_opts = Keyword.put(read_ash_opts(opts, requester), :not_found_error?, false)

    with :ok <- authorize_requester(requester),
         {:ok, id} <- session_id(session_or_id),
         {:ok, %RelaySession{} = session} <- RelaySession.get_by_id(id, read_opts),
         :ok <- require_operation_identity(session, operation),
         {:ok, %AgentCommand{} = command} <-
           AgentCommand.get_by_id(query_id,
             actor: SystemActor.system(:camera_relay_session_manager),
             not_found_error?: false
           ),
         :ok <- correlate_operation_query(command, session, operation),
         {:ok, observation} <- read_observation(command, session, operation) do
      {:ok,
       %{
         command_id: command.id,
         query_status: query_status(command),
         query_completed_at: command.completed_at,
         observation: observation,
         retirement_proven: false
       }}
    else
      {:ok, nil} -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  defp correlate_operation_query(command, session, operation) do
    if command.command_type == reconciliation_type(operation) and
         command.agent_id == session.agent_id and
         operation_identity_matches?(command.payload, session, operation),
       do: :ok,
       else: {:error, :not_found}
  end

  defp operation_identity_matches?(payload, session, operation) when is_map(payload) do
    payload["operation_id"] == operation_id(session, operation) and
      payload["relay_session_id"] == session.id and
      payload["source_incarnation_id"] == session.source_incarnation_id
  end

  defp operation_identity_matches?(_payload, _session, _operation), do: false

  defp read_observation(%{status: :completed, result_payload: payload}, session, operation)
       when is_map(payload) do
    state = payload["state"]

    if state in observation_states(operation) and
         operation_identity_matches?(payload, session, operation) and
         observation_source_matches?(payload, session) do
      {:ok,
       Map.take(payload, [
         "state",
         "operation_id",
         "relay_session_id",
         "source_incarnation_id",
         "camera_source_id",
         "stream_profile_id"
       ])}
    else
      {:error, invalid_observation(operation)}
    end
  end

  defp read_observation(%{status: :completed}, _session, operation),
    do: {:error, invalid_observation(operation)}

  defp read_observation(_command, _session, _operation), do: {:ok, nil}

  defp observation_source_matches?(%{"state" => "unknown"} = payload, session) do
    Map.get(payload, "camera_source_id", session.camera_source_id) == session.camera_source_id and
      Map.get(payload, "stream_profile_id", session.stream_profile_id) ==
        session.stream_profile_id
  end

  defp observation_source_matches?(payload, session) do
    payload["camera_source_id"] == session.camera_source_id and
      payload["stream_profile_id"] == session.stream_profile_id
  end

  defp query_status(%{status: status, expires_at: expires_at})
       when status in [:queued, :sent, :acknowledged, :running] do
    if DateTime.after?(expires_at, DateTime.utc_now()), do: status, else: :expired
  end

  defp query_status(command), do: command.status

  defp operation_id(session, :open), do: session.command_id
  defp operation_id(session, :close), do: session.close_command_id
  defp reconciliation_type(:open), do: "camera.reconcile_relay_open"
  defp reconciliation_type(:close), do: "camera.reconcile_relay_stop"
  defp observation_states(:open), do: ["pending", "succeeded", "failed", "unknown"]
  defp observation_states(:close), do: ["pending", "completed", "unresolved", "unknown"]
  defp invalid_observation(:open), do: :invalid_open_observation
  defp invalid_observation(:close), do: :invalid_stop_observation
  defp unknown_identity(:open), do: :unknown_open_identity
  defp unknown_identity(:close), do: :unknown_stop_identity

  defp require_operation_identity(session, operation) do
    id = operation_id(session, operation)
    incarnation = session.source_incarnation_id

    if is_binary(id) and id != "" and is_binary(incarnation) and incarnation != "",
      do: :ok,
      else: {:error, unknown_identity(operation)}
  end

  defp dispatch_reconciliation(:open, agent_id, payload, opts),
    do: AgentCommandBus.reconcile_camera_relay_open(agent_id, payload, opts)

  defp dispatch_reconciliation(:close, agent_id, payload, opts),
    do: AgentCommandBus.reconcile_camera_relay_stop(agent_id, payload, opts)

  defp dispatch_reserved_session(session, requester, opts, write_opts) do
    dispatch = Keyword.get(opts, :dispatch_open, &dispatch_open_command/4)
    payload = Map.take(session, [:camera_source_id, :stream_profile_id, :lease_token])
    payload = Map.put(payload, :relay_session_id, session.id)

    payload =
      if opts[:insecure_skip_verify] == true,
        do: Map.put(payload, :insecure_skip_verify, true),
        else: payload

    case dispatch.(
           session.agent_id,
           payload,
           opts
           |> dispatch_opts(requester, session.gateway_id)
           |> Keyword.put(:command_id, session.command_id),
           requester
         ) do
      {:ok, command_id} when command_id == session.command_id ->
        RelayOwnership.with_session(
          session.id,
          fn owner, current ->
            if RelayOwnership.current?(owner, current),
              do: {:ok, current},
              else: {:error, :ownership_lost}
          end,
          write_opts
        )

      {:ok, _other_command_id} ->
        {:error, :relay_command_id_mismatch}

      {:error, reason} = error ->
        fail_dispatch(session, reason, "request_open", write_opts)
        error
    end
  end

  defp reserve_close(_owner, %{status: status} = session, _reason, _opts, _write_opts)
       when status in [:closing, :closed, :failed], do: {:ok, {:retain, session}}

  defp reserve_close(owner, session, reason, opts, write_opts) do
    case RelayOwnership.adopt(owner, session, write_opts) do
      {:ok, owner} ->
        fenced_close(owner, session, reason, opts, write_opts)

      {:error, :ambiguous_live_relays} = error ->
        if authenticated_legacy?(session),
          do: legacy_session_close(owner, session, reason, opts, write_opts),
          else: error

      {:error, _} = error ->
        error
    end
  end

  defp fenced_close(owner, session, reason, opts, write_opts) do
    close =
      cond do
        force_close?(opts) ->
          IngestOwnership.begin_close(owner, write_opts)

        soft_viewer_release?(reason) and session.viewer_count > 0 ->
          {:error, :consumers_active}

        true ->
          # Retention is decided under the profile lock before a nested refusal
          # can roll back the surrounding transaction.
          with :ok <- IngestOwnership.require_idle(owner, write_opts),
               do: IngestOwnership.begin_idle_close(owner, write_opts)
      end

    case close do
      {:ok, _closing} -> commit_session_close(session, reason, write_opts)
      {:error, :consumers_active} -> {:ok, {:retain, session}}
      {:error, _} = error -> error
    end
  end

  defp authenticated_legacy?(%{status: :active, media_ingest_id: id})
       when is_binary(id) and id != "", do: true

  defp authenticated_legacy?(_session), do: false

  defp legacy_session_close(owner, session, reason, opts, write_opts) do
    cond do
      force_close?(opts) ->
        commit_session_close(session, reason, write_opts)

      session.viewer_count > 0 ->
        {:ok, {:retain, session}}

      true ->
        case IngestOwnership.require_idle(owner, write_opts) do
          :ok -> commit_session_close(session, reason, write_opts)
          {:error, :consumers_active} -> {:ok, {:retain, session}}
          {:error, _} = error -> error
        end
    end
  end

  defp commit_session_close(session, reason, write_opts) do
    with {:ok, updated} <-
           RelaySession.request_close(session, %{close_reason: reason}, write_opts),
         do: {:ok, {:close, updated}}
  end

  defp dispatch_reserved_close(session, reason, requester, opts, write_opts) do
    dispatch = Keyword.get(opts, :dispatch_close, &dispatch_close_command/4)

    case dispatch.(
           session.agent_id,
           %{
             relay_session_id: session.id,
             source_incarnation_id: session.source_incarnation_id,
             reason: reason
           },
           opts
           |> dispatch_opts(requester, session.gateway_id)
           |> Keyword.put(:command_id, session.close_command_id),
           requester
         ) do
      {:ok, command_id} when command_id == session.close_command_id ->
        {:ok, session}

      {:ok, _other_command_id} ->
        {:error, :relay_command_id_mismatch}

      {:error, failure} = error ->
        fail_dispatch(session, failure, "request_close", write_opts)
        error
    end
  end

  defp fail_dispatch(session, reason, stage, write_opts) do
    _ =
      RelaySessionLifecycle.fail_session(
        session.id,
        session.media_ingest_id,
        %{
          failure_reason: format_reason(reason),
          close_reason: "relay session failed"
        },
        write_opts
      )

    maybe_record_session_failure(session, nil, reason, stage)
  end

  defp dispatch_open_command(agent, payload, opts, _actor),
    do: AgentCommandBus.start_camera_relay(agent, payload, opts)

  defp dispatch_close_command(agent, payload, opts, _actor),
    do: AgentCommandBus.stop_camera_relay(agent, payload, opts)

  defp dispatch_opts(opts, actor, gateway) do
    opts
    |> Keyword.drop([
      :dispatch_open,
      :dispatch_close,
      :control_gateway_resolver,
      :write_actor,
      :reason,
      :scope,
      :return_origin?
    ])
    |> Keyword.put(:actor, actor)
    |> Keyword.put(:required_gateway_node, gateway)
  end

  defp resolve_current_source_gateway(source, opts, write_opts) do
    resolver =
      Keyword.get(
        opts,
        :control_gateway_resolver,
        &AgentCommandBus.resolve_control_gateway_node/2
      )

    case resolver.(source.assigned_agent_id, source.assigned_gateway_id) do
      {:ok, gateway} when is_binary(gateway) and gateway != "" ->
        if gateway == source.assigned_gateway_id,
          do: {:ok, source},
          else: Source.update_source(source, %{assigned_gateway_id: gateway}, write_opts)

      {:error, _} = error ->
        error

      _ ->
        {:error, :control_gateway_unavailable}
    end
  end

  # A retired camera (device deleted, removed by an operator or by its vendor) is
  # never streamed; its recordings stay reachable through the recording paths.
  defp refuse_retired(%Source{retired_at: nil}), do: :ok
  defp refuse_retired(%Source{}), do: {:error, :camera_retired}

  # A camera explicitly marked offline, unavailable, or disabled cannot be
  # streamed; fail fast before reserving a relay or dispatching an agent
  # command that would wait for an RTSP timeout. Unknown, nil, and degraded
  # sources remain openable.
  defp refuse_unavailable(%Source{availability_status: status}) when is_binary(status) do
    normalized = status |> String.trim() |> String.downcase()

    if normalized in @unavailable_statuses,
      do: {:error, {:camera_unavailable, normalized}},
      else: :ok
  end

  defp refuse_unavailable(%Source{}), do: :ok

  # The stored gateway is only a hint; resolve_current_source_gateway/3 asks the
  # agent's live control session for the authoritative gateway node.
  defp validate_source_assignment(source) do
    if blank?(source.assigned_agent_id),
      do: {:error, "camera source is not assigned to an edge agent"},
      else: :ok
  end

  defp force_close?(opts), do: opts[:force] == true or opts[:force_close] == true

  defp soft_viewer_release?(reason) do
    reason = reason |> to_string() |> String.downcase() |> String.trim()

    reason == "" or String.contains?(reason, "viewer disconnected") or
      String.contains?(reason, "viewer closed")
  end

  defp session_id(%{id: id}), do: session_id(id)
  defp session_id(id) when is_binary(id), do: {:ok, id}
  defp session_id(_), do: {:error, :invalid_session}

  defp maybe_record_session_failure(session, source, reason, stage) do
    %{
      relay_boundary: "core",
      relay_session_id: Map.get(session, :id),
      agent_id: Map.get(session, :agent_id) || Map.get(source || %{}, :assigned_agent_id),
      gateway_id: Map.get(session, :gateway_id) || Map.get(source || %{}, :assigned_gateway_id),
      camera_source_id: Map.get(session, :camera_source_id),
      stream_profile_id: Map.get(session, :stream_profile_id),
      relay_status: Map.get(session, :status),
      failure_reason: format_reason(reason),
      reason: format_reason(reason),
      stage: stage
    }
    |> RelayHealthEventRouter.record_session_failure()
    |> case do
      :ok -> :ok
      {:error, _router_error} -> :ok
    end
  end

  defp requested_by_id(nil), do: nil
  defp requested_by_id(%{id: id}) when is_binary(id), do: id
  defp requested_by_id(%{id: id}), do: to_string(id)
  defp requested_by_id(%{email: email}) when is_binary(email), do: email
  defp requested_by_id(_), do: nil

  defp resolve_requester(opts) do
    case Keyword.get(opts, :scope) do
      %{user: user} when not is_nil(user) ->
        user

      _ ->
        Keyword.get(opts, :actor, SystemActor.system(:camera_relay_session_manager))
    end
  end

  # Opening a relay starts an agent pulling the camera's stream, so every
  # user-initiated open needs live-video access, not just inventory access. This
  # refuses a caller with none at all; the camera or session itself is then read
  # as the caller, so one outside their device groups is `:not_found`. System
  # actors (agent- and lifecycle-driven opens) are exempt.
  defp authorize_requester(requester) do
    if Access.any?(requester, Access.view_permission()), do: :ok, else: {:error, :forbidden}
  end

  defp resolve_write_actor(opts) do
    Keyword.get(opts, :write_actor, SystemActor.system(:camera_relay_session_manager))
  end

  defp read_ash_opts(opts, actor) do
    case Keyword.get(opts, :scope) do
      nil ->
        [actor: actor]

      scope ->
        [scope: scope]
    end
  end

  defp write_ash_opts(actor), do: [actor: actor]

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(nil), do: true
  defp blank?(_), do: false
end
