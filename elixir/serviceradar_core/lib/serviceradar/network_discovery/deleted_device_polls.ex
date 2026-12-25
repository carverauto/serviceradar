defmodule ServiceRadar.NetworkDiscovery.DeletedDevicePolls do
  @moduledoc false
  # Discovery evidence that reached a device and left it deleted, recorded as sightings when an
  # operator deleted that device. The reference is the mapper job; a record without one falls
  # back to the agent that polled.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  @unknown_job "mapper"

  # `entry` is the mapper's polled or sighted device, `record` the interface or topology record
  # that reported it.
  @spec record([{String.t(), map(), map() | nil}]) :: :ok
  def record(polls) do
    DeletedDeviceSightings.record(
      :mapper,
      Enum.map(polls, fn {device_uid, entry, record} ->
        record = record || %{}

        %{
          device_uid: device_uid,
          observer_ref: observer_ref(record),
          address: entry.device_ip,
          hostname: Map.get(record, :neighbor_system_name),
          mac: entry.macs
        }
      end)
    )
  end

  defp observer_ref(record) do
    job_id(Map.get(record, :metadata)) || Map.get(record, :agent_id) || @unknown_job
  end

  defp job_id(%{"mapper_job_id" => id}) when is_binary(id) and id != "", do: id
  defp job_id(_metadata), do: nil
end
