defmodule ServiceRadarAgentGateway.ControlStreamSession do
  @moduledoc """
  Tracks an agent control stream and routes command/config messages.
  """

  use GenServer

  alias ServiceRadar.AgentCommands.PubSub
  alias ServiceRadar.Automation.Ansible.AutomationResultSanitizer
  alias ServiceRadar.Automation.Ansible.SafeFailureEvidence
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Edge.ProxmoxConsolePubSub
  alias ServiceRadar.Edge.RemoteAccessFileTransfers
  alias ServiceRadar.Edge.RemoteAccessPubSub
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadarAgentGateway.AgentRegistryProxy
  alias ServiceRadarAgentGateway.Config
  alias ServiceRadarAgentGateway.ConfigChunks
  alias ServiceRadarAgentGateway.ConfigSyncForwarder
  alias ServiceRadarAgentGateway.ControlStreamTelemetry
  alias ServiceRadarAgentGateway.CoreNodeForwarder
  alias ServiceRadarAgentGateway.EdgeRecordSpoolReport

  require Logger

  @max_command_result_payload_bytes 64 * 1024
  # Catalog and bounded event projections can legitimately exceed the generic
  # command cap. They are still constrained to a small gRPC-safe envelope and
  # pass through the schema-specific AWX sanitizer before broadcast.
  @max_awx_command_result_payload_bytes 3 * 1024 * 1024
  # A camera still is at most 256 KiB, which is 342 KiB as base64.
  @max_camera_snapshot_result_payload_bytes 384 * 1024
  @config_push_retry_initial_ms 100
  @config_push_retry_max_ms 5_000
  @sweep_lease_refresh_retry_initial_ms 500
  @sweep_lease_refresh_retry_max_ms 60_000
  @config_push_chunks_capability "config_push_chunks"
  @sweep_lease_capability "sweep_lease_v1"
  @camera_ptz_capability "camera_ptz"
  @sweep_lease_hello_digests_capability "sweep_lease_hello_digests:v1"
  # grpc-go's default client receive limit, which agents keep.
  @legacy_config_push_max_bytes 4 * 1024 * 1024

  @type state :: %{
          stream: GRPC.Server.Stream.t(),
          agent_id: String.t() | nil,
          partition_id: String.t() | nil,
          connected_at: DateTime.t(),
          registered_identity: map() | nil,
          capabilities: [String.t()],
          config_version: String.t() | nil,
          applied_plugin_assignments: [map()],
          commands: %{optional(String.t()) => map()},
          registry_key: term() | nil,
          gateway_node: String.t(),
          last_synced_config_version: String.t() | nil,
          pending_config_version: String.t() | nil,
          pending_config_base: String.t() | nil,
          pending_config_acknowledged: boolean(),
          pending_config_persisted: boolean(),
          config_push_sync: map() | nil
        }

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def register(pid, agent_id, partition_id, capabilities, identity_context \\ nil, control_hello \\ nil) do
    GenServer.call(
      pid,
      {:register, agent_id, partition_id, capabilities, identity_context, control_hello}
    )
  end

  def handle_message(pid, %Monitoring.ControlStreamRequest{} = message, identity_context \\ nil) do
    GenServer.cast(pid, {:message, message, identity_context})
  end

  def send_command(pid, %Monitoring.CommandRequest{} = command, context \\ %{}) do
    GenServer.call(pid, {:send_command, command, context})
  end

  def push_config(pid, %Monitoring.AgentConfigResponse{} = config) do
    GenServer.call(pid, {:push_config, config})
  end

  @doc "Sends one encoded `SweepLeaseV1` to the agent as `SweepLeaseChunk`s."
  def push_sweep_lease(pid, sweep_group_id, payload) when is_binary(sweep_group_id) and is_binary(payload) do
    GenServer.call(pid, {:push_sweep_lease, sweep_group_id, payload})
  end

  def send_console_frame(pid, frame) when is_map(frame) do
    GenServer.call(pid, {:send_console_frame, frame})
  end

  def send_console_frame(pid, frame, expected_control_evidence) when is_map(frame) do
    GenServer.call(pid, {:send_console_frame, frame, expected_control_evidence})
  end

  @impl true
  def init(opts) do
    stream = Keyword.fetch!(opts, :stream)

    {:ok,
     %{
       stream: stream,
       agent_id: nil,
       partition_id: nil,
       connected_at: DateTime.utc_now(),
       registered_identity: nil,
       capabilities: [],
       config_version: nil,
       applied_plugin_assignments: [],
       installed_sweep_lease_digests: %{},
       commands: %{},
       registry_key: nil,
       gateway_node: Atom.to_string(node()),
       last_synced_config_version: nil,
       last_synced_section_statuses: [],
       config_state_write: nil,
       pending_config_version: nil,
       pending_config_base: nil,
       pending_config_acknowledged: false,
       pending_config_persisted: false,
       config_push_sync: nil,
       sweep_lease_refresh: nil
     }}
  end

  @impl true
  def handle_call({:register, agent_id, partition_id, capabilities, identity_context, control_hello}, _from, state) do
    with {:ok, {agent_id, partition_id}} <- canonical_control_principal(agent_id, partition_id),
         :ok <- validate_registration_identity(identity_context, agent_id, partition_id) do
      state =
        state
        |> Map.put(:agent_id, agent_id)
        |> Map.put(:partition_id, partition_id)
        |> Map.put(
          :registered_identity,
          normalize_identity_context(identity_context, agent_id, partition_id)
        )
        |> Map.put(:capabilities, normalize_capabilities(capabilities))
        |> update_control_evidence(control_hello)

      metadata = control_registration_metadata(state)
      key = control_registry_key(partition_id, agent_id)

      case register_session(key, metadata) do
        :ok ->
          state = state |> Map.put(:registry_key, key) |> sync_delivery_capabilities()

          state =
            state
            |> forward_reported_config_version(control_hello)
            |> forward_reported_section_statuses(control_hello)

          ControlStreamTelemetry.connected(self(), %{
            gateway_id: Config.gateway_id(),
            partition_id: partition_id
          })

          # A config-change broadcast that fired while this agent was offline
          # silently dropped because no live session existed. Push now so the
          # agent gets a stale config corrected immediately rather than waiting
          # for its next poll cycle. The push is delivered to this session
          # directly: core's view of the cluster registry lags this
          # registration, most of all during rolling restarts.
          send(self(), :push_config_on_connect)

          {:reply, :ok, state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:send_command, command, context}, _from, state) do
    response = %Monitoring.ControlStreamResponse{payload: {:command, command}}

    case send_stream_reply(state.stream, response) do
      {:ok, stream} ->
        log_command_dispatch(state, command)

        {:reply, {:ok, command.command_id}, track_command(%{state | stream: stream}, command, context)}

      {:error, reason} ->
        Logger.warning(
          "Failed to dispatch command to agent",
          [agent_id: safe_log_identifier(state.agent_id)] ++
            SafeFailureEvidence.log_metadata(reason)
        )

        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:push_config, config}, from, state) do
    if repeats_pending_push?(state, config) do
      # Core skips a push only when the agent has acknowledged that version, so
      # an agent that has not acknowledged a pushed version is sent the same
      # full config again on every dependency write. Resending it on the same
      # stream gives the agent nothing new; a reconnected agent opens a new
      # session, and its config poll still fetches the version it lacks.
      {:reply, :ok, state}
    else
      case handle_call({:push_config, config, :report_delivery}, from, state) do
        {:reply, {:ok, _delivery}, state} -> {:reply, :ok, state}
        refused -> refused
      end
    end
  end

  # Core sends this request only to sessions that register with
  # `reports_config_delivery`. A run depends on this configuration, so a push
  # that the agent has not acknowledged is sent again.
  def handle_call({:push_config, config, :report_delivery}, _from, state) do
    if runs_config?(state, config) do
      {:reply, {:ok, :held}, state}
    else
      deliver_config_push(config, state)
    end
  end

  def handle_call({:send_console_frame, frame}, _from, state) do
    dispatch_console_frame(frame, nil, state)
  end

  def handle_call({:send_console_frame, frame, expected_control_evidence}, _from, state) do
    dispatch_console_frame(frame, expected_control_evidence, state)
  end

  # Core's ServiceRadar.Camera.PtzSession decides who may move the camera.
  def handle_call({:send_camera_ptz_request, %Monitoring.CameraPtzRequest{} = request}, _from, state) do
    if @camera_ptz_capability in state.capabilities do
      response = %Monitoring.ControlStreamResponse{payload: {:camera_ptz_request, request}}

      case send_stream_reply(state.stream, response) do
        {:ok, stream} -> {:reply, :ok, %{state | stream: stream}}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:reply, {:error, :agent_upgrade_required}, state}
    end
  end

  # A sweep lease travels as SweepLeaseChunks, only to agents that advertise they reassemble
  # them. Core decides what to push (ServiceRadar.SweepJobs.LeaseDelivery).
  def handle_call({:push_sweep_lease, sweep_group_id, payload}, _from, state) do
    with :ok <- require_sweep_lease_capability(state),
         {:ok, chunks} <- ConfigChunks.sweep_lease_chunks(sweep_group_id, payload) do
      responses =
        Enum.map(chunks, &%Monitoring.ControlStreamResponse{payload: {:sweep_lease_chunk, &1}})

      case send_stream_replies(state.stream, responses) do
        {:ok, stream} -> {:reply, :ok, %{state | stream: stream}}
        {:error, reason} -> {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The agent can replace a push through its config poll. An unacknowledged push
  # counts only while the agent still reports the version it had at the push.
  defp repeats_pending_push?(state, config) do
    pushed_version(config) == state.pending_config_version and unacknowledged_push?(state) and
      state.config_version == state.pending_config_base
  end

  defp runs_config?(state, config) do
    version = pushed_version(config)
    version != nil and version == state.config_version and not unacknowledged_push?(state)
  end

  defp unacknowledged_push?(state) do
    state.pending_config_version != nil and not state.pending_config_acknowledged
  end

  defp pushed_version(%Monitoring.AgentConfigResponse{not_modified: false} = config),
    do: normalize_config_version(config.config_version)

  defp pushed_version(_config), do: nil

  defp deliver_config_push(config, state) do
    with :ok <- validate_config_push(config),
         {:ok, responses} <- config_push_responses(config, state) do
      previous_pending = pending_config_state(state)
      state = mark_config_push_pending(state, config)
      {:noreply, state} = refresh_control_registration(state)

      case send_stream_replies(state.stream, responses) do
        {:ok, stream} ->
          {:reply, {:ok, :sent}, forward_config_push(%{state | stream: stream}, config)}

        {:error, reason} ->
          state = restore_pending_config_state(state, previous_pending)
          {:noreply, state} = refresh_control_registration(state)
          {:reply, {:error, reason}, state}
      end
    else
      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_console_frame(frame, expected_control_evidence, state) do
    case normalize_console_frame(frame) do
      {:ok, frame} ->
        dispatch_verified_console_frame(frame, expected_control_evidence, state)

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp dispatch_verified_console_frame(frame, expected_control_evidence, state) do
    case verify_expected_control_evidence(state, expected_control_evidence) do
      :ok -> send_console_frame_reply(frame, state)
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp send_console_frame_reply(frame, state) do
    response = %Monitoring.ControlStreamResponse{payload: {:console_frame, frame}}

    case send_stream_reply(state.stream, response) do
      {:ok, stream} ->
        {:reply, :ok, %{state | stream: stream}}

      {:error, reason} ->
        Logger.warning(
          "Failed to send Proxmox console frame to agent",
          [agent_id: safe_log_identifier(state.agent_id)] ++
            SafeFailureEvidence.log_metadata(reason)
        )

        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_cast({:message, %Monitoring.ControlStreamRequest{} = message, identity_context}, state) do
    case verify_message_identity(state, identity_context) do
      :ok ->
        handle_verified_message(message, state)

      {:error, reason} ->
        audit_message_identity_rejection(reason, state, identity_context)
        {:stop, :normal, state}
    end
  end

  @impl true
  def handle_info(:push_config_on_connect, state) do
    if registered_agent?(state) do
      session = self()
      %{agent_id: agent_id, partition_id: partition_id, config_version: config_version} = state

      Task.start(fn -> push_current_config(session, agent_id, partition_id, config_version) end)
      {:noreply, start_sweep_lease_refresh(state)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info({:retry_sweep_lease_refresh, attempt}, %{sweep_lease_refresh: {:waiting, attempt}} = state),
    do: {:noreply, run_sweep_lease_refresh(state, attempt)}

  def handle_info({:retry_sweep_lease_refresh, _attempt}, state), do: {:noreply, state}

  # Core started the refresh. Watching it is how a refresh that ends without a result (it
  # crashed, or its node went down) is noticed; a result that already arrived left this state.
  @impl true
  def handle_info(
        {:sweep_lease_refresh_started, attempt, refresh},
        %{sweep_lease_refresh: {:running, attempt, nil}} = state
      )
      when is_pid(refresh) do
    {:noreply, %{state | sweep_lease_refresh: {:running, attempt, Process.monitor(refresh)}}}
  end

  def handle_info({:sweep_lease_refresh_started, _attempt, _refresh}, state), do: {:noreply, state}

  @impl true
  def handle_info(
        {:sweep_lease_refresh_result, attempt, result},
        %{sweep_lease_refresh: {:running, attempt, monitor}} = state
      ) do
    if monitor, do: Process.demonitor(monitor, [:flush])
    {:noreply, sweep_lease_refreshed(state, attempt, result)}
  end

  def handle_info({:sweep_lease_refresh_result, _attempt, _result}, state), do: {:noreply, state}

  @impl true
  def handle_info(
        {:DOWN, monitor, :process, _refresh, reason},
        %{sweep_lease_refresh: {:running, attempt, monitor}} = state
      )
      when is_reference(monitor) do
    Logger.warning(
      "Sweep lease refresh ended on core without a result; retrying",
      [agent_id: safe_log_identifier(state.agent_id)] ++ SafeFailureEvidence.log_metadata(reason)
    )

    {:noreply, sweep_lease_refreshed(state, attempt, {:error, :refresh_ended})}
  end

  @impl true
  def handle_info({:retry_config_push_sync, ref}, %{config_push_sync: %{ref: ref}} = state),
    do: {:noreply, persist_config_push(state)}

  def handle_info({:retry_config_push_sync, _ref}, state), do: {:noreply, state}

  @impl true
  def handle_info({:config_push_sync_result, ref, result}, %{config_push_sync: %{ref: ref}} = state),
    do: state |> config_push_persisted(result) |> refresh_control_registration()

  def handle_info({:config_push_sync_result, _ref, _result}, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    if state.agent_id do
      Logger.info(
        "Control stream session ended",
        [
          agent_id: safe_log_identifier(state.agent_id),
          pending_commands: map_size(state.commands)
        ] ++ SafeFailureEvidence.log_metadata(reason)
      )
    end

    _ = sync_delivery_capabilities(state)

    if state.registry_key && Process.whereis(ProcessRegistry.registry_name()) do
      ProcessRegistry.unregister(state.registry_key)
    end

    :ok
  end

  defp register_session(key, metadata) do
    unregister_legacy_session_keys(key)

    case ProcessRegistry.register(key, metadata) do
      {:ok, _pid} ->
        :ok

      {:error, {:already_registered, pid}} when pid == self() ->
        update_existing_session_registration(key, metadata)

      {:error, {:already_registered, pid}} ->
        {:error, {:control_session_already_registered, pid}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_existing_session_registration(key, metadata) do
    case ProcessRegistry.update_value(key, fn _current -> metadata end) do
      :error -> {:error, :control_session_registration_lost}
      {_new, _old} -> :ok
    end
  end

  defp refresh_control_registration(%{agent_id: nil} = state), do: {:noreply, state}

  defp refresh_control_registration(state) do
    if Process.whereis(ProcessRegistry.registry_name()) do
      refresh_available_control_registration(state)
    else
      Logger.warning(
        "Skipped control stream registration refresh because registry is unavailable",
        agent_id: safe_log_identifier(state.agent_id)
      )

      {:noreply, state}
    end
  end

  defp refresh_available_control_registration(state) do
    key = state.registry_key || control_registry_key(state.partition_id, state.agent_id)

    metadata = control_registration_metadata(state)

    :ok = register_session(key, metadata)

    Logger.debug("Refreshed control stream registration",
      agent_id: safe_log_identifier(state.agent_id)
    )

    {:noreply, %{state | registry_key: key}}
  end

  defp handle_verified_message(%Monitoring.ControlStreamRequest{} = message, state) do
    case message.payload do
      {:command_ack, ack} ->
        log_command_ack(state, ack)
        broadcast_ack(ack, state)
        {:noreply, state}

      {:command_progress, progress} ->
        log_command_progress(state, progress)
        broadcast_progress(progress, state)
        {:noreply, state}

      {:command_result, result} ->
        {command_meta, commands} = Map.pop(state.commands, result.command_id, %{})
        result = enforce_command_result_payload_cap(result, command_meta)
        broadcast_result(result, command_meta, state)
        {:noreply, %{state | commands: commands}}

      {:config_ack, ack} ->
        Logger.debug("Agent config ack",
          agent_id: safe_log_identifier(state.agent_id),
          config_version: safe_log_identifier(ack.config_version),
          section_count: length(ack.section_statuses)
        )

        state =
          state
          |> update_control_evidence(ack)
          |> acknowledge_pending_config(ack.config_version)

        {:noreply, state} = refresh_control_registration(state)
        {:noreply, forward_config_ack(state, ack)}

      {kind, frame} when kind in [:console_frame, :camera_ptz_event] ->
        broadcast_frame(frame, state)
        {:noreply, state}

      {kind, _message} = payload when kind in [:sweep_lease_ack, :sweep_lease_slot_refusal] ->
        {:noreply, handle_sweep_lease_payload(payload, state)}

      {:hello, hello} ->
        state =
          state
          |> update_control_evidence(hello)
          |> acknowledge_pending_config(hello.config_version)

        state = sync_delivery_capabilities(state)
        {:noreply, state} = refresh_control_registration(state)

        {:noreply,
         state
         |> record_spool_health(hello)
         |> forward_reported_config_version(hello)
         |> forward_reported_section_statuses(hello)}

      nil ->
        {:noreply, state}
    end
  end

  defp control_registration_metadata(state) do
    %{
      agent_id: state.agent_id,
      partition_id: state.partition_id,
      capabilities: state.capabilities,
      config_version: state.config_version,
      pending_config_version: state.pending_config_version,
      reports_config_delivery: true,
      forwards_camera_ptz_prepare: true,
      applied_plugin_assignments: state.applied_plugin_assignments,
      connected_at: state.connected_at,
      gateway_node: state.gateway_node
    }
  end

  defp sync_delivery_capabilities(%{agent_id: agent_id, partition_id: partition_id} = state)
       when is_binary(agent_id) and is_binary(partition_id) do
    _ = AgentRegistryProxy.sync_delivery_capabilities(partition_id, agent_id, state.capabilities)
    state
  end

  defp sync_delivery_capabilities(state), do: state

  # This comparison and the stream write execute in one GenServer call. A
  # config ACK/push or reconnect therefore cannot replace the authenticated
  # evidence between authorization and dispatch.
  defp verify_expected_control_evidence(_state, nil), do: :ok

  defp verify_expected_control_evidence(state, expected) when is_map(expected) do
    current = %{
      control_session_pid: self(),
      agent_id: state.agent_id,
      gateway_node: state.gateway_node,
      capabilities: state.capabilities,
      config_version: state.config_version,
      pending_config_version: state.pending_config_version,
      applied_plugin_assignments: state.applied_plugin_assignments
    }

    expected_snapshot = %{
      control_session_pid: map_value(expected, :control_session_pid),
      agent_id: map_value(expected, :agent_id),
      gateway_node: map_value(expected, :gateway_node),
      capabilities: map_value(expected, :capabilities),
      config_version: map_value(expected, :config_version),
      pending_config_version: map_value(expected, :pending_config_version),
      applied_plugin_assignments: map_value(expected, :applied_plugin_assignments)
    }

    cond do
      state.pending_config_version != nil ->
        {:error, :console_config_transition_pending}

      current != expected_snapshot ->
        {:error, :console_control_session_changed}

      true ->
        :ok
    end
  end

  defp verify_expected_control_evidence(_state, _expected), do: {:error, :console_control_evidence_unavailable}

  defp update_control_evidence(state, %Monitoring.ControlStreamHello{} = hello) do
    capabilities = normalize_capabilities(hello.capabilities)

    %{
      state
      | capabilities: capabilities,
        config_version: normalize_config_version(hello.config_version),
        applied_plugin_assignments: normalize_applied_plugin_assignments(hello.applied_plugin_assignments),
        installed_sweep_lease_digests: installed_sweep_lease_digests(capabilities, hello.installed_sweep_lease_digests)
    }
  end

  defp update_control_evidence(state, %Monitoring.ConfigAck{} = ack) do
    %{
      state
      | config_version: normalize_config_version(ack.config_version),
        applied_plugin_assignments: normalize_applied_plugin_assignments(ack.applied_plugin_assignments)
    }
  end

  defp update_control_evidence(state, _message), do: state

  defp normalize_config_version(version) when is_binary(version) do
    case String.trim(version) do
      "" -> nil
      value -> value
    end
  end

  defp normalize_config_version(_version), do: nil

  defp normalize_capabilities(capabilities) do
    capabilities
    |> List.wrap()
    |> Enum.flat_map(fn
      capability when is_binary(capability) ->
        case String.trim(capability) do
          "" -> []
          value -> [value]
        end

      _capability ->
        []
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc false
  def normalize_applied_plugin_assignments(assignments) when is_list(assignments) do
    if length(assignments) > 1_024 do
      []
    else
      assignments
      |> Enum.reduce_while({:ok, %{}}, &reduce_plugin_assignment/2)
      |> case do
        {:ok, normalized} ->
          normalized
          |> Map.values()
          |> Enum.sort_by(&{&1.assignment_id, &1.plugin_id})

        :error ->
          []
      end
    end
  end

  def normalize_applied_plugin_assignments(_assignments), do: []

  # The hello's installed sweep lease digests (group id to hex SHA-256 of the
  # installed push payload), kept for the session's lease refresh so core can
  # skip re-issuing a window the agent already holds. The map is authoritative
  # only when the same hello advertises `sweep_lease_hello_digests:v1`; without
  # it, or for anything but a small binary-to-binary map, the session keeps no
  # digests, which re-issues everything: the safe direction.
  defp installed_sweep_lease_digests(capabilities, digests) do
    if @sweep_lease_hello_digests_capability in capabilities,
      do: normalize_installed_sweep_lease_digests(digests),
      else: %{}
  end

  defp normalize_installed_sweep_lease_digests(digests) when is_map(digests) do
    if map_size(digests) > 1_024 do
      %{}
    else
      digests
      |> Enum.reduce_while({:ok, %{}}, fn
        {group, digest}, {:ok, acc} when is_binary(group) and is_binary(digest) ->
          {:cont, {:ok, Map.put(acc, group, digest)}}

        _entry, _acc ->
          {:halt, :error}
      end)
      |> case do
        {:ok, normalized} -> normalized
        :error -> %{}
      end
    end
  end

  defp normalize_installed_sweep_lease_digests(_digests), do: %{}

  defp reduce_plugin_assignment(assignment, {:ok, normalized}) do
    with {:ok, proof} <- normalize_plugin_assignment_proof(assignment),
         key = {proof.assignment_id, proof.plugin_id},
         false <- Map.has_key?(normalized, key) do
      {:cont, {:ok, Map.put(normalized, key, proof)}}
    else
      _ -> {:halt, :error}
    end
  end

  defp normalize_plugin_assignment_proof(%Monitoring.PluginAssignmentPolicyAck{} = proof) do
    assignment_id = trimmed_string(proof.assignment_id)
    plugin_id = trimmed_string(proof.plugin_id)
    fingerprint = trimmed_string(proof.assignment_policy_fingerprint)

    if assignment_id != nil and plugin_id in ["proxmox-inventory", "proxmox-console"] and
         is_integer(proof.assignment_policy_version) and proof.assignment_policy_version > 0 and
         valid_policy_fingerprint?(fingerprint) do
      {:ok,
       %{
         assignment_id: assignment_id,
         plugin_id: plugin_id,
         assignment_policy_version: proof.assignment_policy_version,
         assignment_policy_fingerprint: fingerprint
       }}
    else
      {:error, :invalid_plugin_assignment_policy_ack}
    end
  end

  defp normalize_plugin_assignment_proof(_proof), do: {:error, :invalid_plugin_assignment_policy_ack}

  defp trimmed_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed_string(_value), do: nil

  defp valid_policy_fingerprint?(fingerprint) when is_binary(fingerprint),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, fingerprint)

  defp valid_policy_fingerprint?(_fingerprint), do: false

  defp normalize_identity_context(nil, _agent_id, _partition_id), do: nil

  defp normalize_identity_context(identity_context, agent_id, partition_id) when is_map(identity_context) do
    %{
      component_id: Map.get(identity_context, :component_id, agent_id),
      partition_id: Map.get(identity_context, :partition_id, partition_id),
      component_type: Map.get(identity_context, :component_type),
      cert_fingerprint_sha256: Map.get(identity_context, :cert_fingerprint_sha256)
    }
  end

  defp verify_message_identity(%{registered_identity: nil}, _identity_context), do: :ok
  defp verify_message_identity(_state, nil), do: {:error, :missing_identity_context}

  defp verify_message_identity(%{registered_identity: registered}, identity_context) when is_map(identity_context) do
    identity_context = normalize_identity_context(identity_context, nil, nil)

    cond do
      identity_context.component_id != registered.component_id ->
        {:error, :component_id_mismatch}

      identity_context.partition_id != registered.partition_id ->
        {:error, :partition_id_mismatch}

      identity_context.component_type != registered.component_type ->
        {:error, :component_type_mismatch}

      identity_context.cert_fingerprint_sha256 != registered.cert_fingerprint_sha256 ->
        {:error, :certificate_fingerprint_mismatch}

      true ->
        :ok
    end
  end

  defp verify_message_identity(_state, _identity_context), do: {:error, :invalid_identity_context}

  defp audit_message_identity_rejection(reason, state, identity_context) do
    metadata = %{
      reason: reason,
      agent_id: state.agent_id,
      partition_id: state.partition_id,
      identity_component_id: map_identity_value(identity_context, :component_id),
      identity_partition_id: map_identity_value(identity_context, :partition_id),
      identity_component_type: map_identity_value(identity_context, :component_type)
    }

    :telemetry.execute(
      [:serviceradar, :control_stream, :message, :rejected],
      %{count: 1},
      metadata
    )

    Logger.warning("Rejected control stream message identity", Map.to_list(metadata))
  end

  defp map_identity_value(identity_context, key) when is_map(identity_context), do: Map.get(identity_context, key)

  defp map_identity_value(_identity_context, _key), do: nil

  defp unregister_legacy_session_keys({:agent_control, _partition_id, agent_id, _node}) do
    # Horde.Registry.unregister/2 only removes keys owned by the calling
    # process. These calls therefore clean up this session's rolling-upgrade
    # aliases without being able to evict another authenticated principal.
    ProcessRegistry.unregister({:agent_control, agent_id, node()})
    ProcessRegistry.unregister({:agent_control, agent_id})
  end

  defp unregister_legacy_session_keys(_key), do: :ok

  defp control_registry_key(partition_id, agent_id), do: {:agent_control, partition_id, agent_id, node()}

  defp canonical_control_principal(agent_id, partition_id) do
    with agent_id when is_binary(agent_id) <- trimmed_string(agent_id),
         partition_id when is_binary(partition_id) <- trimmed_string(partition_id) do
      {:ok, {agent_id, partition_id}}
    else
      _ -> {:error, :invalid_control_principal}
    end
  end

  defp validate_registration_identity(nil, _agent_id, _partition_id), do: :ok

  defp validate_registration_identity(identity_context, agent_id, partition_id) when is_map(identity_context) do
    identity = normalize_identity_context(identity_context, nil, nil)

    cond do
      identity.component_id != agent_id -> {:error, :component_id_mismatch}
      identity.partition_id != partition_id -> {:error, :partition_id_mismatch}
      true -> :ok
    end
  end

  defp validate_registration_identity(_identity_context, _agent_id, _partition_id),
    do: {:error, :invalid_identity_context}

  @spec send_stream_reply(GRPC.Server.Stream.t(), struct()) ::
          {:ok, GRPC.Server.Stream.t()} | {:error, term()}
  defp send_stream_reply(stream, response) do
    sender =
      Application.get_env(
        :serviceradar_agent_gateway,
        :control_stream_reply,
        &GRPC.Server.send_reply/2
      )

    {:ok, sender.(stream, response)}
  rescue
    error ->
      {:error, error}
  catch
    kind, reason ->
      {:error, {kind, reason}}
  end

  defp broadcast_ack(ack, state) do
    command_meta = Map.get(state.commands, ack.command_id, %{})

    case verified_command_type(command_meta, ack.command_type) do
      {:ok, command_type} ->
        data =
          command_meta
          |> Map.merge(base_command_metadata(state))
          |> Map.merge(%{
            command_id: ack.command_id,
            command_type: command_type,
            message: ack.message,
            timestamp: ack.timestamp
          })

        data |> AutomationResultSanitizer.sanitize_ack() |> PubSub.broadcast_ack()

      {:error, expected_type} ->
        log_command_type_mismatch(state, ack.command_id, expected_type, ack.command_type, "ack")
    end
  end

  defp broadcast_progress(progress, state) do
    command_meta = Map.get(state.commands, progress.command_id, %{})
    payload = decode_payload(progress.payload_json)

    case verified_command_type(command_meta, progress.command_type) do
      {:ok, command_type} ->
        data =
          command_meta
          |> Map.merge(base_command_metadata(state))
          |> Map.merge(%{
            command_id: progress.command_id,
            command_type: command_type,
            progress_percent: progress.progress_percent,
            message: progress.message,
            timestamp: progress.timestamp,
            payload: payload
          })

        data |> AutomationResultSanitizer.sanitize_progress() |> PubSub.broadcast_progress()

      {:error, expected_type} ->
        log_command_type_mismatch(
          state,
          progress.command_id,
          expected_type,
          progress.command_type,
          "progress"
        )
    end
  end

  defp broadcast_result(result, command_meta, state) do
    data = result_data(result, command_meta, state)

    safe_data = AutomationResultSanitizer.sanitize(data)
    log_command_result(state, safe_data)
    PubSub.broadcast_result(safe_data)
  end

  defp result_data(result, command_meta, state) do
    case verified_command_type(command_meta, result.command_type) do
      {:ok, command_type} ->
        command_meta
        |> Map.merge(base_command_metadata(state))
        |> Map.merge(%{
          command_id: result.command_id,
          command_type: command_type,
          success: result.success,
          message: result.message,
          timestamp: result.timestamp,
          payload: decode_payload(result.payload_json)
        })

      {:error, expected_type} ->
        log_command_type_mismatch(
          state,
          result.command_id,
          expected_type,
          result.command_type,
          "result"
        )

        command_meta
        |> Map.merge(base_command_metadata(state))
        |> Map.merge(%{
          command_id: result.command_id,
          command_type: expected_type,
          success: false,
          message: "command type mismatch",
          failure_reason: "command_type_mismatch",
          timestamp: result.timestamp,
          payload: %{}
        })
    end
  end

  defp broadcast_frame(%Monitoring.CameraPtzEvent{} = event, state) do
    if registered_agent?(state), do: PtzPubSub.broadcast_event(event, self())
  end

  defp broadcast_frame(%Monitoring.ConsoleFrame{} = frame, state) do
    session_id = to_string(frame.session_id || "")

    if session_id != "" and registered_agent?(state) do
      frame_payload = %{
        session_id: session_id,
        frame_type: frame.frame_type,
        data: frame.data,
        cols: frame.cols,
        rows: frame.rows,
        reason: frame.reason,
        timestamp: frame.timestamp,
        seq: frame.seq,
        payload_sha256: frame.payload_sha256,
        signature: frame.signature,
        agent_id: state.agent_id,
        partition_id: state.partition_id,
        gateway_node: state.gateway_node
      }

      ProxmoxConsolePubSub.broadcast_frame(session_id, frame_payload)
      RemoteAccessPubSub.broadcast_frame(session_id, frame_payload)
      _ = handle_file_transfer_frame(frame_payload)
    end
  end

  @doc false
  def handle_file_transfer_frame(frame_payload) when is_map(frame_payload) do
    if RemoteAccessFileTransfers.agent_frame?(frame_payload) do
      case core_call(RemoteAccessFileTransfers, :handle_agent_frame, [frame_payload]) do
        {:error, :core_unavailable} = error ->
          Logger.warning("Remote access file transfer failed because core is unavailable",
            agent_id: safe_log_identifier(Map.get(frame_payload, :agent_id)),
            reason: :core_unavailable
          )

          error

        {:error, reason} = error ->
          Logger.warning("Remote access file transfer frame handling failed",
            agent_id: safe_log_identifier(Map.get(frame_payload, :agent_id)),
            reason: inspect(reason)
          )

          error

        result ->
          result
      end
    else
      :ignore
    end
  rescue
    error ->
      Logger.warning("Remote access file transfer frame raised unexpectedly",
        agent_id: safe_log_identifier(Map.get(frame_payload, :agent_id)),
        reason: Exception.message(error)
      )

      {:error, :file_transfer_failed}
  end

  defp core_call(mod, fun, args, timeout \\ 5_000) do
    case CoreNodeForwarder.call_unwrap(
           mod,
           fun,
           args,
           timeout: timeout,
           badrpc_error: :core_unavailable
         ) do
      {:error, :peer_too_old} -> {:error, :core_unavailable}
      result -> result
    end
  end

  defp require_sweep_lease_capability(state) do
    if @sweep_lease_capability in state.capabilities,
      do: :ok,
      else: {:error, :sweep_lease_unsupported}
  end

  # Record the agent's lease reports on core. Fire-and-forget, like a config ack: a core outage
  # must not stall the control stream. An unrecorded ack only makes core resend the whole lease
  # window later, and the agent re-sends every refusal it holds on each reconnect.
  defp handle_sweep_lease_payload({:sweep_lease_ack, ack}, state),
    do: forward_to_core(state, &ConfigSyncForwarder.record_sweep_lease_ack(&1, ack))

  defp handle_sweep_lease_payload({:sweep_lease_slot_refusal, refusal}, state),
    do: forward_to_core(state, &ConfigSyncForwarder.record_sweep_lease_slot_refusal(&1, refusal))

  defp forward_to_core(state, record) do
    if registered_agent?(state) do
      agent_id = state.agent_id

      {:ok, _pid} = Task.start(fn -> record.(agent_id) end)
    end

    state
  end

  # Persist the acked version + per-section statuses on core (wedge detection).
  # Fire-and-forget: a core outage must not stall the agent's control stream.
  # A sectioned ack replaces the stored statuses, so it also becomes the baseline
  # the hello debounce compares against.
  defp forward_config_ack(state, ack) do
    if registered_agent?(state) do
      agent_id = state.agent_id

      state
      |> enqueue_config_state_write(fn -> ConfigSyncForwarder.record_config_ack(agent_id, ack) end)
      |> Map.put(:last_synced_config_version, ack.config_version)
      |> put_synced_section_statuses(ack.section_statuses)
    else
      state
    end
  end

  defp enqueue_config_state_write(state, fun) when is_function(fun, 0) do
    previous = state.config_state_write

    {:ok, pid} =
      Task.start(fn ->
        await_config_state_write(previous)
        fun.()
      end)

    %{state | config_state_write: pid}
  end

  defp await_config_state_write(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    end
  end

  defp await_config_state_write(_previous), do: :ok

  defp put_synced_section_statuses(state, [_ | _] = statuses), do: %{state | last_synced_section_statuses: statuses}

  defp put_synced_section_statuses(state, _statuses), do: state

  # Every heartbeat hello carries a fresh sample of the agent's edge-record spool. Recording only
  # the stream's first hello would leave core reporting the backlog the agent had at connect time
  # for as long as the stream stays up, long after the agent drained it.
  defp record_spool_health(state, hello) do
    spool = EdgeRecordSpoolReport.from_hello(hello)

    if registered_agent?(state) and spool != nil do
      track_spool_health(state.agent_id, spool)
    end

    state
  end

  # The tracker's table does not exist when registries are disabled; the hello still keeps its
  # stream.
  defp track_spool_health(agent_id, spool) do
    ServiceRadar.AgentTracker.track_agent(agent_id, %{edge_record_spool: spool})
  rescue
    ArgumentError -> :ok
  end

  # A heartbeat hello reports the agent's committed config version (set only after a
  # fully-successful apply) — forward it as a whole-version ack so versions applied
  # via the poll path (which never stream-acks) do not read as unacknowledged.
  # Debounced on the version so the 60s heartbeat does not spam core.
  defp forward_reported_config_version(state, %Monitoring.ControlStreamHello{} = hello) do
    version = to_string(hello.config_version || "")

    if registered_agent?(state) and version != "" and version != state.last_synced_config_version do
      agent_id = state.agent_id

      state
      |> enqueue_config_state_write(fn -> ConfigSyncForwarder.record_reported_version(agent_id, version) end)
      |> Map.put(:last_synced_config_version, version)
    else
      state
    end
  end

  defp forward_reported_config_version(state, _hello), do: state

  # A hello from a current agent carries its per-section config apply state,
  # including a section that is deferring the commit (no ack is sent then).
  # Forward it so core can name the section in a config_ack_timeout wedge.
  # Debounced on the reported statuses so the 60s heartbeat does not spam core;
  # a hello without statuses (older agents) forwards nothing.
  defp forward_reported_section_statuses(
         state,
         %Monitoring.ControlStreamHello{config_section_statuses: [_ | _] = statuses} = hello
       ) do
    if registered_agent?(state) and statuses != state.last_synced_section_statuses do
      agent_id = state.agent_id

      state
      |> enqueue_config_state_write(fn ->
        ConfigSyncForwarder.record_section_statuses(agent_id, hello)
      end)
      |> put_synced_section_statuses(statuses)
    else
      state
    end
  end

  defp forward_reported_section_statuses(state, _hello), do: state

  # Record the pushed config version on core
  # (`ConfigSyncForwarder.record_config_push/2`). Core keeps the no-ack anchor
  # on the oldest outstanding push.
  # The write runs outside the session, so a slow core delays neither the delivery
  # report nor the next command. The live session still owns retry state and
  # keeps the registry marked pending until both persistence and an exact agent
  # acknowledgement have completed.
  defp forward_config_push(state, %Monitoring.AgentConfigResponse{} = config) do
    version = normalize_config_version(config.config_version)

    if registered_agent?(state) and version != nil and not config.not_modified do
      persist_config_push(%{state | config_push_sync: %{ref: make_ref(), version: version, attempt: 0}})
    else
      state
    end
  end

  # A full config without an authoritative version cannot be represented in
  # live pending evidence or correlated with a later ACK. Never put such a
  # transition on the authenticated stream; otherwise a console open could be
  # authorized against the previous policy while the agent applies unversioned
  # assignments.
  defp validate_config_push(%Monitoring.AgentConfigResponse{not_modified: false} = config) do
    if normalize_config_version(config.config_version) == nil do
      {:error, :invalid_config_version}
    else
      :ok
    end
  end

  defp validate_config_push(%Monitoring.AgentConfigResponse{}), do: :ok

  # Agents that advertise config_push_chunks reassemble a pushed config from
  # AgentConfigChunks. Older agents only accept one message, and grpc-go rejects
  # one above its default receive limit by tearing down the whole control
  # stream, so an oversized push is refused here and left to the agent's
  # chunked config poll.
  defp config_push_responses(config, state) do
    if @config_push_chunks_capability in state.capabilities do
      chunked_config_push_responses(config, state)
    else
      single_config_push_response(config, state)
    end
  end

  defp chunked_config_push_responses(config, state) do
    chunks = ConfigChunks.chunks(state.agent_id || "", config)

    Logger.info("Pushing chunked config to agent",
      agent_id: safe_log_identifier(state.agent_id),
      config_version: config.config_version,
      chunks: length(chunks),
      bytes: ConfigChunks.size(config)
    )

    {:ok, Enum.map(chunks, &%Monitoring.ControlStreamResponse{payload: {:config_chunk, &1}})}
  rescue
    error in GRPC.RPCError ->
      Logger.warning("Refused config push that exceeds the config stream budget",
        agent_id: safe_log_identifier(state.agent_id),
        config_version: config.config_version,
        reason: error.message
      )

      {:error, :config_push_too_large}
  end

  defp single_config_push_response(config, state) do
    response = %Monitoring.ControlStreamResponse{payload: {:config, config}}
    bytes = response |> Protobuf.Encoder.encode_to_iodata() |> IO.iodata_length()

    if bytes <= @legacy_config_push_max_bytes do
      {:ok, [response]}
    else
      Logger.warning(
        "Refused single-message config push above the agent receive limit; the agent picks it up on its next config poll",
        agent_id: safe_log_identifier(state.agent_id),
        config_version: config.config_version,
        bytes: bytes,
        limit_bytes: @legacy_config_push_max_bytes
      )

      {:error, :config_push_too_large}
    end
  end

  defp send_stream_replies(stream, responses) do
    Enum.reduce_while(responses, {:ok, stream}, fn response, {:ok, stream} ->
      case send_stream_reply(stream, response) do
        {:ok, stream} -> {:cont, {:ok, stream}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp persist_config_push(%{agent_id: agent_id, config_push_sync: %{ref: ref, version: version}} = state) do
    session = self()

    enqueue_config_state_write(state, fn ->
      send(session, {:config_push_sync_result, ref, record_config_push(agent_id, version)})
    end)
  end

  defp record_config_push(agent_id, version) do
    ConfigSyncForwarder.record_config_push(agent_id, version)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp config_push_persisted(%{config_push_sync: %{version: version}} = state, :ok) do
    state
    |> Map.put(:config_push_sync, nil)
    |> mark_pending_config_persisted(version)
  end

  defp config_push_persisted(%{config_push_sync: sync} = state, {:error, _reason}) do
    attempt = sync.attempt + 1
    Process.send_after(self(), {:retry_config_push_sync, sync.ref}, config_push_retry_delay(attempt))
    %{state | config_push_sync: %{sync | attempt: attempt}}
  end

  defp config_push_retry_delay(attempt) do
    multiplier = Integer.pow(2, min(max(attempt - 1, 0), 10))
    min(@config_push_retry_initial_ms * multiplier, @config_push_retry_max_ms)
  end

  defp mark_config_push_pending(state, %Monitoring.AgentConfigResponse{} = config) do
    version = normalize_config_version(config.config_version)

    if config.not_modified or version == nil do
      state
    else
      %{
        state
        | pending_config_version: version,
          pending_config_base: state.config_version,
          pending_config_acknowledged: false,
          pending_config_persisted: false
      }
    end
  end

  defp acknowledge_pending_config(state, version) do
    version = normalize_config_version(version)

    if version != nil and version == state.pending_config_version do
      state
      |> Map.put(:pending_config_acknowledged, true)
      |> maybe_clear_pending_config()
    else
      state
    end
  end

  defp mark_pending_config_persisted(state, version) do
    if version == state.pending_config_version do
      state
      |> Map.put(:pending_config_persisted, true)
      |> maybe_clear_pending_config()
    else
      state
    end
  end

  defp maybe_clear_pending_config(%{pending_config_acknowledged: true, pending_config_persisted: true} = state) do
    %{
      state
      | pending_config_version: nil,
        pending_config_base: nil,
        pending_config_acknowledged: false,
        pending_config_persisted: false
    }
  end

  defp maybe_clear_pending_config(state), do: state

  defp pending_config_state(state) do
    Map.take(state, [
      :pending_config_version,
      :pending_config_base,
      :pending_config_acknowledged,
      :pending_config_persisted,
      :config_push_sync
    ])
  end

  defp restore_pending_config_state(state, previous_pending) do
    Map.merge(state, previous_pending)
  end

  # Runs outside the session so the core round trip never blocks the stream.
  # The version is the one the agent reported on this stream, so an agent
  # already running the current config is not sent it again.
  defp push_current_config(session, agent_id, partition_id, config_version) do
    case ConfigSyncForwarder.fetch_config_if_changed(agent_id, partition_id, config_version) do
      {:ok, config} -> deliver_config_push(session, agent_id, config)
      :not_modified -> :ok
      {:error, _reason} -> :ok
    end
  end

  # One successful refresh per session: a repeated registration finds it running, waiting or
  # done. A failed attempt is retried with backoff until it succeeds or the session ends.
  defp start_sweep_lease_refresh(%{sweep_lease_refresh: nil} = state) do
    if @sweep_lease_capability in state.capabilities,
      do: run_sweep_lease_refresh(state, 0),
      else: state
  end

  defp start_sweep_lease_refresh(state), do: state

  # Only starting the refresh is a call to core, made outside the session so the round trip
  # never blocks the stream. The refresh itself reissues every unrun slot of the agent's
  # leases and has no fixed duration: core runs it as its own process and sends this session
  # `{:sweep_lease_refresh_result, attempt, result}`. A start that fails is reported the same
  # way, so one handler decides between done and retry.
  defp run_sweep_lease_refresh(state, attempt) do
    session = self()
    agent_id = state.agent_id
    digests = Map.get(state, :installed_sweep_lease_digests, %{})

    Task.start(fn ->
      case start_refresh_on_core(agent_id, session, attempt, digests) do
        {:ok, refresh} -> send(session, {:sweep_lease_refresh_started, attempt, refresh})
        {:error, _reason} = error -> send(session, {:sweep_lease_refresh_result, attempt, error})
      end
    end)

    %{state | sweep_lease_refresh: {:running, attempt, nil}}
  end

  defp start_refresh_on_core(agent_id, session, attempt, digests) do
    ConfigSyncForwarder.start_sweep_lease_refresh(agent_id, session, attempt, digests)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp sweep_lease_refreshed(state, _attempt, :ok), do: %{state | sweep_lease_refresh: :done}

  defp sweep_lease_refreshed(state, attempt, _error) do
    next_attempt = attempt + 1
    multiplier = Integer.pow(2, min(attempt, 10))
    delay = min(@sweep_lease_refresh_retry_initial_ms * multiplier, @sweep_lease_refresh_retry_max_ms)
    Process.send_after(self(), {:retry_sweep_lease_refresh, next_attempt}, delay)
    %{state | sweep_lease_refresh: {:waiting, next_attempt}}
  end

  defp deliver_config_push(session, agent_id, config) do
    case push_config(session, config) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Failed to push current config to reconnected agent",
          [agent_id: safe_log_identifier(agent_id)] ++ SafeFailureEvidence.log_metadata(reason)
        )
    end
  catch
    # The stream closed before the config arrived; the next session pushes again.
    :exit, _reason -> :ok
  end

  defp registered_agent?(state) do
    is_binary(state.agent_id) and String.trim(state.agent_id) != ""
  end

  @doc false
  def normalize_console_frame(%Monitoring.ConsoleFrame{} = frame), do: {:ok, frame}

  def normalize_console_frame(frame) when is_map(frame) do
    session_id = frame |> map_value(:session_id) |> to_string()
    frame_type = frame |> map_value(:frame_type) |> to_string()

    if session_id == "" or frame_type == "" do
      {:error, :invalid_console_frame}
    else
      {:ok,
       %Monitoring.ConsoleFrame{
         session_id: session_id,
         frame_type: frame_type,
         data: map_value(frame, :data) || "",
         cols: uint32(map_value(frame, :cols)),
         rows: uint32(map_value(frame, :rows)),
         reason: map_value(frame, :reason) || "",
         timestamp: timestamp(map_value(frame, :timestamp)),
         seq: uint64(map_value(frame, :seq)),
         payload_sha256: map_value(frame, :payload_sha256) || "",
         signature: map_value(frame, :signature) || "",
         assignment_policy_version: uint64(map_value(frame, :assignment_policy_version)),
         assignment_policy_fingerprint: map_value(frame, :assignment_policy_fingerprint) || ""
       }}
    end
  end

  def normalize_console_frame(_frame), do: {:error, :invalid_console_frame}

  defp map_value(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp uint32(value) when is_integer(value) and value > 0, do: min(value, 65_535)
  defp uint32(_value), do: 0

  defp uint64(value) when is_integer(value) and value > 0, do: value
  defp uint64(_value), do: 0

  defp timestamp(value) when is_integer(value) and value > 0, do: value
  defp timestamp(_value), do: System.system_time(:second)

  defp base_command_metadata(state) do
    %{
      agent_id: state.agent_id,
      partition_id: state.partition_id,
      gateway_node: state.gateway_node
    }
  end

  defp decode_payload(nil), do: nil
  defp decode_payload(<<>>), do: nil

  defp decode_payload(payload) when is_binary(payload) do
    case Jason.decode(payload) do
      {:ok, decoded} -> decoded
      {:error, _} -> nil
    end
  end

  defp enforce_command_result_payload_cap(%Monitoring.CommandResult{} = result, command_meta) do
    expected_type = Map.get(command_meta, :command_type) || Map.get(command_meta, "command_type")

    cap =
      cond do
        AutomationResultSanitizer.protected_command?(expected_type) ->
          @max_awx_command_result_payload_bytes

        expected_type == "camera.capture_snapshot" ->
          @max_camera_snapshot_result_payload_bytes

        true ->
          @max_command_result_payload_bytes
      end

    if byte_size(result.payload_json || <<>>) > cap do
      %{
        result
        | success: false,
          message: "command result payload exceeded byte cap",
          payload_json: Jason.encode!(%{"error" => "payload_too_large"})
      }
    else
      result
    end
  end

  defp log_command_dispatch(state, command) do
    Logger.info("Dispatching command to agent",
      agent_id: safe_log_identifier(state.agent_id),
      command_type: safe_log_identifier(command.command_type),
      command_id: safe_log_identifier(command.command_id)
    )
  end

  defp log_command_ack(state, ack) do
    Logger.info("Command ack from agent",
      agent_id: safe_log_identifier(state.agent_id),
      command_type: safe_log_identifier(ack.command_type),
      command_id: safe_log_identifier(ack.command_id)
    )
  end

  defp log_command_progress(state, progress) do
    Logger.info("Command progress from agent",
      agent_id: safe_log_identifier(state.agent_id),
      command_type: safe_log_identifier(progress.command_type),
      command_id: safe_log_identifier(progress.command_id),
      progress_percent: progress.progress_percent
    )
  end

  defp log_command_result(state, data) do
    payload = Map.get(data, :payload)

    Logger.info("Command result from agent",
      agent_id: safe_log_identifier(state.agent_id),
      command_type: safe_log_identifier(Map.get(data, :command_type)),
      command_id: safe_log_identifier(Map.get(data, :command_id)),
      success: Map.get(data, :success) == true,
      payload_field_count: if(is_map(payload), do: map_size(payload), else: 0)
    )
  end

  defp safe_log_identifier(value) when is_binary(value) do
    if byte_size(value) <= 128 and Regex.match?(~r/\A[A-Za-z0-9_.:-]+\z/, value),
      do: value,
      else: "invalid"
  end

  defp safe_log_identifier(_value), do: "invalid"

  defp verified_command_type(command_meta, reported_type) do
    expected_type = Map.get(command_meta, :command_type) || Map.get(command_meta, "command_type")

    if is_binary(expected_type) and expected_type != "" and expected_type != reported_type,
      do: {:error, expected_type},
      else: {:ok, expected_type || reported_type}
  end

  defp log_command_type_mismatch(state, command_id, expected_type, reported_type, phase) do
    Logger.warning("Rejected mismatched command status",
      agent_id: safe_log_identifier(state.agent_id),
      command_id: safe_log_identifier(command_id),
      expected_command_type: safe_log_identifier(expected_type),
      reported_command_type: safe_log_identifier(reported_type),
      phase: phase
    )
  end

  defp track_command(state, command, context) do
    command_meta =
      context
      |> normalize_context()
      |> Map.put_new(:command_id, command.command_id)
      |> Map.put_new(:command_type, command.command_type)
      |> Map.put_new(:agent_id, state.agent_id)
      |> Map.put_new(:partition_id, state.partition_id)
      |> Map.put_new(:sent_at, DateTime.utc_now())

    %{state | commands: Map.put(state.commands, command.command_id, command_meta)}
  end

  defp normalize_context(context) when is_map(context), do: context
  defp normalize_context(context) when is_list(context), do: Map.new(context)
  defp normalize_context(_), do: %{}
end
