defmodule ServiceRadar.NetworkDiscovery.MapperRun do
  @moduledoc "Shared dispatch for scheduled and operator-triggered mapper runs."

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.NetworkDiscovery.MapperTargets

  @no_matches "No eligible seed targets. Check the query, host links and partition or add manual seeds."
  @config_error "Could not refresh the mapper configuration. Check the collector and credentials, then retry."
  @changed_error "The discovery job changed while the run was starting. Retry the run."
  @busy_error "Another discovery run is starting on this collector. Retry in a moment."
  @lock_retries 10
  @dispatch_error "Could not start discovery. Check the collector connection and retry."

  def dispatch(job, opts) do
    if MapperTargets.dynamic?(job) do
      dispatch_selection(job, opts)
    else
      AgentCommandBus.run_mapper_job(job, opts)
    end
  end

  def message(:agent_offline),
    do: "No online mapper-capable agent is available in this partition."

  def message({:agent_offline, _id}), do: "The assigned mapper agent is offline."
  def message({:seed_selection, message}), do: message
  def message(_reason), do: @dispatch_error

  defp dispatch_selection(%{enabled: false}, _opts) do
    {:error, {:seed_selection, "Enable the discovery job before running its query."}}
  end

  defp dispatch_selection(job, opts) do
    with {:ok, selection} <- resolve(job, opts),
         {:ok, session} <- collector(job) do
      serialize(session, fn -> start(job, session, selection, opts) end)
    end
  end

  defp start(job, session, selection, opts) do
    with {:ok, config_hash} <- refresh(session, selection) do
      AgentCommandBus.run_mapper_job(
        %{job | agent_id: session.agent_id},
        Keyword.merge(opts,
          seeds: selection.seeds,
          config_hash: config_hash,
          required_control_session_pid: session.pid
        )
      )
    end
  end

  # A collector holds one mapper configuration. Another run must not replace it
  # between this run's configuration and its command.
  defp serialize(session, fun) do
    lock = {{__MODULE__, session.partition_id, session.agent_id}, self()}

    case :global.trans(lock, fun, [node() | Node.list()], @lock_retries) do
      :aborted -> {:error, {:seed_selection, @busy_error}}
      result -> result
    end
  end

  defp resolve(job, opts) do
    case MapperTargets.for_job(job, opts) do
      {:ok, %{seeds: []}} -> {:error, {:seed_selection, @no_matches}}
      {:ok, selection} -> {:ok, selection}
      {:error, message} -> {:error, {:seed_selection, message}}
    end
  end

  # Pick once. The authenticated session that receives the configuration must
  # also receive the command, even if the collector reconnects in between.
  defp collector(job) do
    eligible = AgentCommandBus.list_online_agents_for_assignment(job.partition, "mapper")

    case Enum.find(eligible, &(is_nil(job.agent_id) or &1.agent_id == job.agent_id)) do
      nil when is_nil(job.agent_id) -> {:error, :agent_offline}
      nil -> {:error, {:agent_offline, job.agent_id}}
      session -> {:ok, session}
    end
  end

  defp refresh(session, selection) do
    case AgentCommandBus.push_mapper_config(session, selection) do
      {:ok, _hash} = ok -> ok
      {:error, :mapper_job_changed} -> {:error, {:seed_selection, @changed_error}}
      {:error, _} -> {:error, {:seed_selection, @config_error}}
    end
  end
end
