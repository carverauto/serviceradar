defmodule ServiceRadar.Inventory.Sync.DeletedDeviceReports do
  @moduledoc false
  # Sync updates withheld because their device stays deleted, recorded as sightings when an
  # operator deleted that device. The reference is the integration source; an update without one
  # falls back to its source name.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  # `reports` pairs a normalized update with the uid it resolved to.
  @spec record([{map(), String.t()}]) :: :ok
  def record(reports) do
    DeletedDeviceSightings.record(
      :sync,
      Enum.map(reports, fn {update, device_uid} ->
        %{
          device_uid: device_uid,
          observer_ref: update.metadata["sync_service_id"] || update.source,
          address: update.ip,
          hostname: update.hostname,
          mac: update.mac
        }
      end)
    )
  end
end
