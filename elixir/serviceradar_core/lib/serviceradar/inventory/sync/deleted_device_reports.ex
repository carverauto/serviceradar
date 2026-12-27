defmodule ServiceRadar.Inventory.Sync.DeletedDeviceReports do
  @moduledoc false
  # Sync updates withheld because their device stays deleted, recorded as sightings when an
  # operator deleted that device. A plugin's report is named by the assignment the agent ran it
  # for, whatever the plugin says about itself. Any other is named by its integration source; an
  # update without one falls back to the source instance it carries, then to its source name.
  #
  # The mapper's device reports come through the same ingest and carry the polling agent as
  # their `sync_service_id`. They are discovery sightings, under the reference that the mapper's
  # interface reports use.

  alias ServiceRadar.Inventory.DeletedDeviceSightings
  alias ServiceRadar.NetworkDiscovery.DeletedDevicePolls

  # `reports` pairs a normalized update with the uid it resolved to.
  @spec record([{map(), String.t()}]) :: :ok
  def record(reports) do
    {mapper, sync} =
      Enum.split_with(reports, fn {update, _uid} ->
        update.source == "mapper" and is_nil(Map.get(update, :plugin_assignment_id))
      end)

    record(:mapper, mapper, &DeletedDevicePolls.observer_ref(&1.metadata, &1.agent_id))
    record(:sync, sync, &sync_ref/1)
  end

  defp sync_ref(update) do
    metadata = update.metadata || %{}

    Enum.find(
      [
        Map.get(update, :plugin_assignment_id),
        metadata["sync_service_id"],
        Map.get(update, :source_instance),
        metadata["source_instance"],
        metadata["integration_source_id"]
      ],
      &(is_binary(&1) and &1 != "")
    ) || update.source
  end

  defp record(kind, reports, observer_ref) do
    DeletedDeviceSightings.record(
      kind,
      Enum.map(reports, fn {update, device_uid} ->
        %{
          device_uid: device_uid,
          observer_ref: observer_ref.(update),
          address: update.ip,
          hostname: update.hostname,
          mac: update.mac,
          observed_at: Map.get(update, :timestamp)
        }
      end)
    )
  end
end
