defmodule ServiceRadar.Inventory.Identity.AgentHostRelink do
  @moduledoc """
  Moves an agent's link to the device that holds the agent's own hardware (DIRE).

  Three records tie an agent to its device: the `agent_id` identifier row, the device's
  `agent_id` attribute and `Agent.device_uid`. Each is written from the others, so once they
  name the wrong device they confirm each other on every check-in. The agent's MACs name the
  real host, but `agent_id` outranks a MAC in resolution, and the merge that would settle the
  conflict is refused because the two devices are known to be different machines. Nothing
  converges: the same guard block is recorded on every check-in.

  The MACs are the only evidence of the four that comes from the machine itself, so they
  decide. `follow_hardware/3` runs before an agent's own check-in is resolved, and moves the
  three records when all of this holds:

    * the `agent_id` identifier names a live device that holds none of the agent's MACs;
    * exactly one other live device holds any of them, counting globally administered unicast
      MACs only;
    * `MergeEngine.distinct_machines_violation/3` refuses to merge that other device into the
      linked one, the direction resolution merges them. A pair it does not refuse is left to the
      ordinary merge;
    * that other device is not another agent's (one agent per device). The refusal is recorded
      as an identity decision.

  Resolution then finds the `agent_id` and the MACs on one device, and has no conflict to
  settle. Only `AgentGatewaySync` calls this: any other source that carries an `agent_id` is
  not the agent describing its own host.

  A lookup that fails is not a miss: any failure leaves every record as it was, and the
  check-in goes on with the stored link.
  """

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.MergeAudit

  require Ash.Query
  require Logger

  @source "agent_gateway_sync"

  @doc """
  Moves the link of `agent_id` to the device holding the MACs in `device_update`, the update
  built from that agent's own check-in, when the rule in the module documentation allows it.
  """
  @spec follow_hardware(String.t(), map(), term()) :: {:moved, String.t()} | :unchanged
  def follow_hardware(agent_id, device_update, actor) do
    ids = Ids.extract_strong_identifiers(device_update)

    evidence = %{
      agent_id: agent_id,
      macs: hardware_macs(ids),
      partition: Ids.ids_get_partition(ids)
    }

    case plan(evidence, actor) do
      {:move, move} -> relink(move, evidence, actor)
      {:refuse, refusal} -> record_refusal(refusal, evidence)
      :keep -> :unchanged
    end
  rescue
    error ->
      Logger.warning(
        "Agent host relink failed for agent #{agent_id}: #{Exception.message(error)}"
      )

      :unchanged
  end

  defp hardware_macs(ids) do
    ids
    |> Ids.ids_get(:macs)
    |> Mac.universal_macs()
    |> Enum.reject(&Mac.multicast_mac?/1)
    |> Enum.sort()
  end

  # -- plan: reads only, and every read raises on failure --------------------------------------

  defp plan(%{macs: []}, _actor), do: :keep

  defp plan(evidence, actor) do
    with %DeviceIdentifier{device_id: linked} = identifier <- agent_identifier(evidence, actor),
         holders = mac_holders(evidence, actor),
         false <- linked in holders,
         %{^linked => %Device{}} = live <- live_devices([linked | holders], actor),
         [host] <- live |> Map.delete(linked) |> Map.values(),
         {guard, _evidence} <- MergeEngine.distinct_machines_violation(host.uid, linked, actor) do
      case other_agents(host, evidence.agent_id, actor) do
        [] -> {:move, %{identifier: identifier, linked: linked, host: host.uid, guard: guard}}
        others -> {:refuse, %{linked: linked, host: host.uid, other_agents: others}}
      end
    else
      _ -> :keep
    end
  end

  defp agent_identifier(%{agent_id: agent_id, partition: partition}, actor) do
    DeviceIdentifier
    |> Ash.Query.filter(
      identifier_type == :agent_id and identifier_value == ^agent_id and partition == ^partition
    )
    |> Ash.read_one!(actor: actor)
  end

  defp mac_holders(%{macs: macs, partition: partition}, actor) do
    DeviceIdentifier
    |> Ash.Query.filter(
      identifier_type == :mac and identifier_value in ^macs and partition == ^partition
    )
    |> Ash.read!(actor: actor)
    |> Enum.map(& &1.device_id)
    |> Enum.uniq()
  end

  defp live_devices(uids, actor) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: false}, actor: actor)
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.stream!(actor: actor)
    |> Map.new(&{&1.uid, &1})
  end

  # Both places a device names its agent, as `AliasGuard` reads them.
  defp other_agents(%Device{} = host, agent_id, actor) do
    identifiers =
      DeviceIdentifier
      |> Ash.Query.filter(device_id == ^host.uid and identifier_type == :agent_id)
      |> Ash.read!(actor: actor)

    [String.trim(host.agent_id || "") | Enum.map(identifiers, & &1.identifier_value)]
    |> Enum.reject(&(&1 in ["", agent_id]))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # -- move ------------------------------------------------------------------------------------

  # The fence locks both device rows, in uid order, so a merge or delete of either waits for
  # this or makes it stale. An identifier can still be registered without moving a revision, so
  # the plan is made again under the locks and must come out the same.
  defp relink(%{linked: linked, host: host} = move, evidence, actor) do
    [linked, host]
    |> Fence.pin_batch()
    |> Fence.fenced_write(:agent_host_relink, fn stale ->
      with 0 <- MapSet.size(stale),
           {:move, %{linked: ^linked, host: ^host} = current} <- plan(evidence, actor) do
        write(current, evidence, actor)
      else
        _ -> {:ok, :unchanged}
      end
    end)
    |> case do
      {:ok, {:moved, _stale}} ->
        Logger.info(
          "Moved agent #{evidence.agent_id} from device #{linked} to #{host}, " <>
            "which holds its MAC (#{move.guard})"
        )

        {:moved, host}

      {:ok, {:unchanged, _stale}} ->
        :unchanged

      {:error, reason} ->
        Logger.warning(
          "Agent host relink failed for agent #{evidence.agent_id}: #{inspect(reason)}"
        )

        :unchanged
    end
  end

  defp write(%{identifier: identifier, linked: linked, host: host} = move, evidence, actor) do
    devices = live_devices([linked, host], actor)

    with {:ok, _} <- release(Map.fetch!(devices, linked), evidence.agent_id, actor),
         {:ok, _} <- Device.bump_identity_revision(Map.fetch!(devices, linked), actor: actor),
         {:ok, _} <- Device.bump_identity_revision(Map.fetch!(devices, host), actor: actor),
         {:ok, _} <- reassign(identifier, %{device_id: host}, actor),
         {:ok, _} <- reassign_agent(evidence.agent_id, host, actor),
         {:ok, _} <- audit(move, evidence, actor) do
      {:ok, :moved}
    end
  end

  # The check-in stamps the attribute on the device it lands on; only the release is ours.
  defp release(%Device{agent_id: agent_id} = device, agent_id, actor) do
    device
    |> Ash.Changeset.for_update(:gateway_sync, %{agent_id: nil})
    |> Ash.update(actor: actor)
  end

  defp release(device, _agent_id, _actor), do: {:ok, device}

  # An agent checking in for the first time has no record yet.
  defp reassign_agent(agent_id, host, actor) do
    case Agent |> Ash.Query.filter(uid == ^agent_id) |> Ash.read_one!(actor: actor) do
      nil -> {:ok, nil}
      %Agent{} = agent -> reassign(agent, %{device_uid: host}, actor)
    end
  end

  defp reassign(record, attrs, actor) do
    record
    |> Ash.Changeset.for_update(:reassign_device, attrs)
    |> Ash.update(actor: actor)
  end

  # "unmerge" is the one reason no reader follows as a redirect: `linked` stays its own device.
  defp audit(%{linked: linked, host: host, guard: guard}, evidence, actor) do
    MergeAudit.record(
      %{
        from_device_id: linked,
        to_device_id: host,
        reason: "unmerge",
        source: @source,
        details: %{
          step: "agent_host_relink",
          agent_uid: evidence.agent_id,
          macs: evidence.macs,
          guard: to_string(guard)
        }
      },
      actor: actor
    )
  end

  defp record_refusal(%{linked: linked, host: host, other_agents: others}, evidence) do
    :ok =
      DecisionLog.record(:policy_block, "agent_host_held_by_other_agent", [linked, host],
        subject: evidence.agent_id,
        source: @source,
        evidence: %{agent_uid: evidence.agent_id, macs: evidence.macs, other_agents: others}
      )

    :unchanged
  end
end
