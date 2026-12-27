defmodule ServiceRadarAgentGateway.AgentRegistryProxy do
  @moduledoc """
  Owns AgentRegistry entries for Go agents connected through the gateway.

  Horde registry entries are tied to the registering process PID. gRPC request
  handlers are short-lived, so this proxy registers agents on a stable PID and
  updates their metadata/heartbeats.

  Because the entries outlive the requests that create them, the proxy also ends
  them:

    * It monitors every control-stream session that reports to it. When an
      agent's last live session on this gateway ends, its entry is marked
      `status: :disconnected`, so `AgentRegistry` stops offering it as a connected
      agent. A later control session marks it connected again, after that
      session is monitored. A status push updates liveness and never sets
      `:connected`.
    * Agents not heard from (no touch, no session report) for the stale window
      and without a live session are unregistered. The window is longer than
      the agent's slowest heartbeat, so this only removes agents that have gone
      away.
  """

  use GenServer

  alias ServiceRadar.AgentRegistry
  alias ServiceRadar.ProcessRegistry

  require Logger

  # Agents send a status heartbeat at least every five minutes.
  @default_stale_after_ms to_timeout(minute: 15)
  @default_sweep_interval_ms to_timeout(minute: 1)
  @sync_attempts 2
  @sync_timeout_ms 1_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec touch_agent(String.t(), map()) :: :ok | {:error, term()}
  def touch_agent(agent_id, metadata) do
    GenServer.call(__MODULE__, {:touch_agent, agent_id, metadata})
  end

  @doc false
  @spec sync_delivery_capabilities(String.t(), String.t(), [String.t()]) ::
          :ok | {:error, :proxy_unavailable}
  def sync_delivery_capabilities(partition_id, agent_id, capabilities)
      when is_binary(partition_id) and is_binary(agent_id) and is_list(capabilities) do
    sync_delivery_capabilities(partition_id, agent_id, capabilities, @sync_attempts)
  end

  defp sync_delivery_capabilities(partition_id, agent_id, capabilities, attempts) do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        try do
          GenServer.call(
            pid,
            {:sync_delivery_capabilities, partition_id, agent_id, capabilities},
            @sync_timeout_ms
          )
        catch
          :exit, reason ->
            retry_delivery_capabilities(partition_id, agent_id, capabilities, attempts, reason)
        end

      nil ->
        retry_delivery_capabilities(partition_id, agent_id, capabilities, attempts, :proxy_unavailable)
    end
  end

  defp retry_delivery_capabilities(partition_id, agent_id, capabilities, attempts, reason) when attempts > 1 do
    Logger.warning("Delivery capability sync for agent #{agent_id} did not finish (#{inspect(reason)}); retrying")

    sync_delivery_capabilities(partition_id, agent_id, capabilities, attempts - 1)
  end

  defp retry_delivery_capabilities(_partition_id, agent_id, _capabilities, _attempts, reason) do
    Logger.warning("Delivery capability sync for agent #{agent_id} failed after retry: #{inspect(reason)}")

    {:error, :proxy_unavailable}
  end

  @doc """
  Unregisters agents that have been silent for the stale window and have no live
  control session. Runs periodically; callable directly to force a pass.
  """
  @spec sweep_stale_agents() :: :ok
  def sweep_stale_agents do
    GenServer.call(__MODULE__, :sweep_stale_agents)
  end

  @impl true
  def init(opts) do
    sweep_interval_ms = Keyword.get(opts, :sweep_interval_ms, @default_sweep_interval_ms)
    schedule_sweep(sweep_interval_ms)

    state = %{
      # agent_id => %{session_pid => {monitor_ref, partition_id}}
      sessions: %{},
      # monitor_ref => {agent_id, session_pid}
      session_refs: %{},
      # agent_id => monotonic ms of the last touch or session report
      last_seen: %{},
      sweep_interval_ms: sweep_interval_ms
    }

    {:ok, Enum.reduce(live_control_sessions(), state, &adopt_live_session/2)}
  end

  @impl true
  def handle_call({:touch_agent, agent_id, metadata}, _from, state) do
    # A push updates liveness. `:connected` is set only after a control
    # session is monitored, so merging a caller's status would make an agent
    # with no session routable again.
    metadata = Map.delete(metadata, :status)

    next_state = mark_seen(state, agent_id)

    case ProcessRegistry.update_value({:agent, agent_id, node()}, fn existing ->
           existing
           |> Map.merge(metadata)
           |> Map.put(:last_heartbeat, DateTime.utc_now())
         end) do
      {_new_metadata, _old_metadata} ->
        {:reply, :ok, next_state}

      :error ->
        case AgentRegistry.register_agent(agent_id, Map.put(metadata, :status, :disconnected)) do
          {:ok, _pid} ->
            {:reply, :ok, next_state}

          {:error, {:already_registered, _pid}} ->
            {:reply, :ok, next_state}
        end
    end
  end

  def handle_call({:sync_delivery_capabilities, partition_id, agent_id, _capabilities}, {session, _tag}, state) do
    state =
      state
      |> mark_seen(agent_id)
      |> track_session(agent_id, session, partition_id)

    {:reply, :ok, state}
  end

  def handle_call(:sweep_stale_agents, _from, state) do
    {:reply, :ok, sweep(state)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    case Map.pop(state.session_refs, ref) do
      {{agent_id, session}, session_refs} ->
        state = %{state | session_refs: session_refs}
        {:noreply, session_ended(state, agent_id, session)}

      {nil, _session_refs} ->
        {:noreply, state}
    end
  end

  def handle_info(:sweep_stale_agents, state) do
    state = sweep(state)
    schedule_sweep(state.sweep_interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp mark_seen(state, agent_id) do
    put_in(state, [:last_seen, agent_id], System.monotonic_time(:millisecond))
  end

  # Sessions report on registration, on every hello and from terminate/2. The
  # one dying in terminate/2 is monitored too, and its :DOWN follows promptly.
  defp track_session(state, agent_id, session, partition_id) when node(session) == node() do
    sessions = Map.get(state.sessions, agent_id, %{})
    new_partition? = !Map.has_key?(sessions, session) and !partition_tracked?(sessions, partition_id)

    state =
      if Map.has_key?(sessions, session) do
        state
      else
        ref = Process.monitor(session)

        %{
          state
          | sessions: Map.put(state.sessions, agent_id, Map.put(sessions, session, {ref, partition_id})),
            session_refs: Map.put(state.session_refs, ref, {agent_id, session})
        }
      end

    # The monitor is in place before the agent becomes routable. An old
    # session's :DOWN that was already handled left the agent disconnected;
    # this marks the live session connected. A :DOWN that arrives afterward
    # sees the new session and does not disconnect it.
    mark_connected(agent_id, partition_id, active_partitions(state, agent_id))
    if new_partition?, do: broadcast_partition_event(:agent_connected_in_partition, agent_id, partition_id)
    state
  end

  defp track_session(state, _agent_id, _session, _partition_id), do: state

  defp session_ended(state, agent_id, session) do
    sessions = Map.get(state.sessions, agent_id, %{})

    partition_id =
      case Map.get(sessions, session) do
        {_ref, partition_id} -> partition_id
        nil -> nil
      end

    remaining = Map.delete(sessions, session)

    state =
      if map_size(remaining) == 0 do
        mark_disconnected(agent_id)
        %{state | sessions: Map.delete(state.sessions, agent_id)}
      else
        state = %{state | sessions: Map.put(state.sessions, agent_id, remaining)}
        active = active_partitions(state, agent_id)

        _ =
          ProcessRegistry.update_value(
            {:agent, agent_id, node()},
            &represent_partition(&1, Enum.min(active, fn -> nil end), active)
          )

        state
      end

    if !partition_tracked?(remaining, partition_id),
      do: broadcast_partition_event(:agent_disconnected_in_partition, agent_id, partition_id)

    state
  end

  defp partition_tracked?(sessions, partition_id) do
    Enum.any?(sessions, fn {_session, {_ref, tracked}} -> tracked == partition_id end)
  end

  defp active_partitions(state, agent_id) do
    state.sessions
    |> Map.get(agent_id, %{})
    |> Enum.map(fn {_session, {_ref, partition_id}} -> partition_id end)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  defp mark_connected(agent_id, partition_id, active) do
    case ProcessRegistry.update_value({:agent, agent_id, node()}, fn existing ->
           existing
           |> Map.put(:status, :connected)
           |> represent_partition(partition_id, active)
         end) do
      {new_metadata, old_metadata} ->
        maybe_broadcast_reconnected(old_metadata, new_metadata)

      :error ->
        :ok
    end
  end

  defp represent_partition(metadata, partition_id, active) when is_binary(partition_id) and partition_id != "" do
    if Map.get(metadata, :partition_id) in active,
      do: metadata,
      else: Map.put(metadata, :partition_id, partition_id)
  end

  defp represent_partition(metadata, _partition_id, _active), do: metadata

  defp mark_disconnected(agent_id) do
    case ProcessRegistry.update_value({:agent, agent_id, node()}, &Map.put(&1, :status, :disconnected)) do
      {_new_metadata, %{status: :connected}} -> broadcast({:agent_disconnected, agent_id})
      _other -> :ok
    end
  end

  defp maybe_broadcast_reconnected(%{status: old_status}, %{status: :connected} = metadata) when old_status != :connected,
    do: broadcast({:agent_registered, metadata})

  defp maybe_broadcast_reconnected(_old_metadata, _new_metadata), do: :ok

  defp sweep(state) do
    now = System.monotonic_time(:millisecond)
    stale_after_ms = stale_after_ms()

    stale =
      for {agent_id, seen_at} <- state.last_seen,
          now - seen_at >= stale_after_ms,
          not Map.has_key?(state.sessions, agent_id),
          do: agent_id

    Enum.reduce(stale, state, &forget_agent/2)
  end

  defp forget_agent(agent_id, state) do
    case ProcessRegistry.lookup({:agent, agent_id, node()}) do
      [{_pid, %{status: :connected} = metadata} | _] ->
        ProcessRegistry.unregister_agent(agent_id)
        broadcast({:agent_disconnected, agent_id})
        broadcast_partition_event(:agent_disconnected_in_partition, agent_id, metadata[:partition_id])

      _other ->
        ProcessRegistry.unregister_agent(agent_id)
    end

    Logger.debug("Unregistered stale agent #{agent_id}")

    %{state | last_seen: Map.delete(state.last_seen, agent_id)}
  end

  defp stale_after_ms do
    Application.get_env(:serviceradar_agent_gateway, :agent_registry_stale_after_ms, @default_stale_after_ms)
  end

  defp schedule_sweep(interval_ms), do: Process.send_after(self(), :sweep_stale_agents, interval_ms)

  defp broadcast_partition_event(event, agent_id, partition_id) when is_binary(partition_id) and partition_id != "" do
    broadcast({event, agent_id, partition_id})
  end

  defp broadcast_partition_event(_event, _agent_id, _partition_id), do: :ok

  defp broadcast(message) do
    Phoenix.PubSub.broadcast(ServiceRadar.PubSub, "agent:registrations", message)
  rescue
    ArgumentError -> :ok
  end

  # After a restart, the proxy re-learns the sessions that are still running from
  # their own registry entries, which die with them.
  defp live_control_sessions do
    if Process.whereis(ProcessRegistry.registry_name()) do
      ProcessRegistry.select_by_type(:agent_control)
    else
      []
    end
  catch
    :exit, _reason -> []
  end

  defp adopt_live_session({{:agent_control, partition_id, agent_id, registry_node}, pid, _metadata}, state)
       when is_binary(partition_id) and is_binary(agent_id) and is_pid(pid) do
    if registry_node == node() and node(pid) == node() and Process.alive?(pid) do
      state
      |> mark_seen(agent_id)
      |> track_session(agent_id, pid, partition_id)
    else
      state
    end
  end

  defp adopt_live_session(_entry, state), do: state
end
