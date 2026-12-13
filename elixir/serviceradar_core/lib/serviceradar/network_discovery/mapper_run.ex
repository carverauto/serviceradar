defmodule ServiceRadar.NetworkDiscovery.MapperRun do
  @moduledoc "Shared dispatch for scheduled and operator-triggered mapper runs."

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.NetworkDiscovery.MapperTargets

  @no_matches "No eligible seed targets. Check the query, host links and partition or add manual seeds."
  @config_error "Could not refresh the mapper configuration. Check the collector and credentials, then retry."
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
    with {:ok, seeds} <- resolve(job, opts),
         {:ok, agent_id} <- collector(job),
         :ok <- refresh(job, agent_id, seeds) do
      AgentCommandBus.run_mapper_job(
        %{job | agent_id: agent_id},
        Keyword.put(opts, :seeds, seeds)
      )
    end
  end

  defp resolve(job, opts) do
    case MapperTargets.for_job(job, opts) do
      {:ok, %{seeds: []}} -> {:error, {:seed_selection, @no_matches}}
      {:ok, %{seeds: seeds}} -> {:ok, seeds}
      {:error, message} -> {:error, {:seed_selection, message}}
    end
  end

  # Pick once. The authenticated recipient of the configuration must also
  # receive the command, even if another collector comes online in between.
  defp collector(job) do
    eligible = AgentCommandBus.list_online_agents_for_assignment(job.partition, "mapper")

    case Enum.find(eligible, &(is_nil(job.agent_id) or &1.agent_id == job.agent_id)) do
      nil when is_nil(job.agent_id) -> {:error, :agent_offline}
      nil -> {:error, {:agent_offline, job.agent_id}}
      session -> {:ok, session.agent_id}
    end
  end

  defp refresh(job, agent_id, seeds) do
    selection = %{
      job_id: job.id,
      name: job.name,
      agent_id: job.agent_id,
      partition: job.partition,
      query: MapperTargets.query(job),
      seeds: seeds
    }

    case AgentCommandBus.push_mapper_config(job.partition, agent_id, selection) do
      :ok -> :ok
      {:error, _} -> {:error, {:seed_selection, @config_error}}
    end
  end
end
