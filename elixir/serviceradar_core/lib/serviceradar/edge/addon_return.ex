defmodule ServiceRadar.Edge.AddonReturn do
  @moduledoc """
  Validates one addressed add-on reply and delivers it over the agent control
  session. Only routing metadata enters the command audit record.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Plugins.AddonAssignment

  require Ash.Query

  @actor SystemActor.system(:addon_returns)

  def decode(%{topic: topic, body: body, headers: headers})
      when is_binary(body) and byte_size(body) <= 65_536 and is_binary(topic) do
    with ["addons", "returns", addon, "v1"] <- String.split(topic, "."),
         true <- Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, addon),
         {:ok, agent} <- header(headers, "sr-agent-id"),
         {:ok, instance} <- header(headers, "sr-addon-instance"),
         {:ok, id} <- header(headers, "nats-msg-id") do
      {:ok, {agent, addon, instance},
       %{addon_id: addon, instance: instance, return_id: id, payload: Base.encode64(body)}}
    else
      _ -> :invalid
    end
  end

  def decode(_), do: :invalid

  defp header(headers, name) when is_list(headers) or is_map(headers) do
    case for(
           {key, value} <- headers,
           is_binary(key),
           String.downcase(key, :ascii) == name,
           do: value
         ) do
      [v] when is_binary(v) and byte_size(v) in 1..512 ->
        if String.valid?(v) and String.trim(v) == v, do: {:ok, v}, else: :invalid

      _ ->
        :invalid
    end
  end

  defp header(_, _), do: :invalid

  def deliver({agent, addon, instance}, frame) do
    with :ok <- check_return_deliverable(addon, frame),
         {:ok, assignments} <- assignments(agent),
         true <- assigned?(assignments, addon, instance),
         [_ | _] <- AgentCommandBus.lookup_control_session_entries(agent),
         {:ok, id} <-
           AgentCommandBus.dispatch(agent, "addon.record_return", Map.delete(frame, :payload),
             transmit_payload: frame,
             ttl_seconds: 12
           ) do
      await_completion(id, System.monotonic_time(:millisecond) + 12_000)
    else
      :reject -> :reject
      false -> :reject
      _ -> :retry
    end
  end

  defp check_return_deliverable("ncm", %{return_id: return_id}) when is_binary(return_id) do
    ServiceRadar.NetworkConfig.Orchestrator.return_deliverable?(return_id)
  end

  defp check_return_deliverable(_, _), do: :ok

  defp assignments(agent) do
    AddonAssignment
    |> Ash.Query.for_read(:by_agent, %{agent_uid: agent}, actor: @actor)
    |> Ash.Query.filter(enabled == true)
    |> Ash.Query.select([:id, :addon_package_id])
    |> Ash.Query.load(addon_package: [:addon_id, :status])
    |> Ash.read()
  end

  @doc false
  def assigned?(assignments, addon, instance) do
    Enum.any?(assignments, fn
      %{id: ^instance, addon_package: %{addon_id: ^addon, status: :approved}} -> true
      _ -> false
    end)
  end

  defp await_completion(id, deadline) do
    case AgentCommand.get_by_id(id, actor: @actor) do
      {:ok, %{status: :completed}} ->
        :ack

      {:ok, %{status: status}} when status in [:queued, :sent, :acknowledged, :running] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(250)
          await_completion(id, deadline)
        else
          :retry
        end

      _ ->
        :retry
    end
  end
end
