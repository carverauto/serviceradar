defmodule ServiceRadar.NetworkDiscovery.DeletedDevicePolls do
  @moduledoc false
  # Discovery evidence that reached a device and left it deleted, recorded as sightings when an
  # operator deleted that device. The reference is the mapper job; a report without one falls
  # back to the agent that polled.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  @unknown_job "mapper"

  # `entry` is the mapper's polled or sighted device, `records` the interface or topology
  # records that reported it. Each job among them is an observer of its own. With
  # `identity_macs`, each job's MAC comes from its own records; without, the MAC the entry reports.
  @spec record([{String.t(), map(), [map()]}], ([map()] -> [String.t()]) | nil) :: :ok
  def record(polls, identity_macs \\ nil) do
    DeletedDeviceSightings.record(
      :mapper,
      Enum.flat_map(polls, fn {device_uid, entry, records} ->
        records
        |> by_observer()
        |> Enum.map(fn {observer_ref, reported} ->
          %{
            device_uid: device_uid,
            observer_ref: observer_ref,
            address: entry.device_ip,
            hostname: reported |> List.first(%{}) |> Map.get(:neighbor_system_name),
            mac: if(identity_macs, do: identity_macs.(reported), else: entry.reported_macs)
          }
        end)
      end)
    )
  end

  @doc "The observer reference of a mapper report with `metadata`, polled by `agent_id`."
  @spec observer_ref(map() | nil, String.t() | nil) :: String.t()
  def observer_ref(%{"mapper_job_id" => id}, _agent_id) when is_binary(id) and id != "", do: id
  def observer_ref(_metadata, agent_id), do: agent_id || @unknown_job

  defp by_observer([]), do: [{@unknown_job, []}]

  defp by_observer(records) do
    Enum.group_by(records, &observer_ref(Map.get(&1, :metadata), Map.get(&1, :agent_id)))
  end
end
