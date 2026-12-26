defmodule ServiceRadar.NetworkDiscovery.DeletedDevicePolls do
  @moduledoc false
  # Discovery evidence that reached a device and left it deleted, recorded as sightings when an
  # operator deleted that device. The reference is the mapper job; a report without one falls
  # back to the agent that polled.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  @unknown_job "mapper"

  # `entry` is the mapper's polled or sighted device, `records` the interface or topology
  # records that reported it. Each job among them is an observer of its own, and its MAC is what
  # `reported_macs` reads from that job's records.
  @spec record([{String.t(), map(), [map()]}], ([map()] -> [String.t()])) :: :ok
  def record(polls, reported_macs) do
    DeletedDeviceSightings.record(
      :mapper,
      Enum.flat_map(polls, fn {device_uid, entry, records} ->
        records
        |> Enum.group_by(&observer_ref(Map.get(&1, :metadata), Map.get(&1, :agent_id)))
        |> Enum.map(fn {observer_ref, [first | _] = reported} ->
          %{
            device_uid: device_uid,
            observer_ref: observer_ref,
            address: entry.device_ip,
            hostname: Map.get(first, :neighbor_system_name),
            mac: reported_macs.(reported),
            observed_at: Map.get(first, :timestamp)
          }
        end)
      end)
    )
  end

  @doc "The observer reference of a mapper report with `metadata`, polled by `agent_id`."
  @spec observer_ref(map() | nil, String.t() | nil) :: String.t()
  def observer_ref(%{"mapper_job_id" => id}, _agent_id) when is_binary(id) and id != "", do: id
  def observer_ref(_metadata, agent_id), do: agent_id || @unknown_job
end
