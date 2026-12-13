defmodule ServiceRadar.NetworkDiscovery.Changes.TriggerMapperRun do
  @moduledoc """
  Dispatches an on-demand mapper run over the agent command bus.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidChanges
  alias ServiceRadar.Changes.DispatchAgentCommand
  alias ServiceRadar.NetworkDiscovery.MapperRun

  @no_online_mapper_message "No online mapper-capable agent is available for this discovery job. Connect one in the selected partition or assign an online mapper agent, then try again."
  @assigned_mapper_offline_message "The assigned mapper agent is offline. Reconnect it or assign an online mapper agent, then try again."

  @impl true
  def change(changeset, _opts, _context) do
    DispatchAgentCommand.after_action(changeset, &dispatch_mapper_job/2)
  end

  @impl true
  # An atomic update never calls change/3, so the hook is registered here too.
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp dispatch_mapper_job(job, opts) do
    case MapperRun.dispatch(job, opts) do
      {:error, {:seed_selection, message}} ->
        {:error, InvalidChanges.exception(fields: [:options], message: message)}

      {:error, :agent_offline} ->
        invalid_assignment(@no_online_mapper_message)

      {:error, {:agent_offline, _agent_id}} ->
        invalid_assignment(@assigned_mapper_offline_message)

      {:error, {:agent_capability_missing, _agent_id, _capability} = reason} ->
        invalid_assignment(MapperRun.message(reason))

      {:error, :registry_unavailable = reason} ->
        invalid_assignment(MapperRun.message(reason))

      result ->
        result
    end
  end

  defp invalid_assignment(message) do
    {:error, InvalidChanges.exception(fields: [:agent_id], message: message)}
  end
end
