defmodule ServiceRadar.Inventory.Sync.DeletedDeviceReports do
  @moduledoc false
  # Sync updates withheld because their device stays deleted, recorded as sightings when an
  # operator deleted that device. The reference is the integration source; an update without one
  # falls back to its source name.
  #
  # The mapper's device reports come through the same ingest and carry the polling agent as
  # their `sync_service_id`. They are discovery sightings, under the reference that the mapper's
  # interface reports use.

  alias ServiceRadar.Inventory.DeletedDeviceSightings
  alias ServiceRadar.NetworkDiscovery.DeletedDevicePolls

  # `reports` pairs a normalized update with the uid it resolved to.
  @spec record([{map(), String.t()}]) :: :ok
  def record(reports) do
    {mapper, sync} = Enum.split_with(reports, fn {update, _uid} -> update.source == "mapper" end)

    record(:mapper, mapper, &DeletedDevicePolls.observer_ref(&1.metadata, &1.agent_id))
    record(:sync, sync, &(&1.metadata["sync_service_id"] || &1.source))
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
          mac: update.mac
        }
      end)
    )
  end
end
