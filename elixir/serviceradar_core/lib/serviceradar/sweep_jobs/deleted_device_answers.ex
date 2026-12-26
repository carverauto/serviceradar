defmodule ServiceRadar.SweepJobs.DeletedDeviceAnswers do
  @moduledoc false
  # Sweep results whose address answered and resolved to a device, recorded as sightings when an
  # operator deleted that device. The caller passes answering results only.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  # Results of a run whose sweep group cannot be resolved.
  @unresolved_group "unresolved"

  @spec record([{String.t(), map()}], String.t() | nil) :: :ok
  def record(answers, sweep_group_id) do
    DeletedDeviceSightings.record(
      :sweep,
      Enum.map(answers, fn {device_uid, result} ->
        %{
          device_uid: device_uid,
          observer_ref: sweep_group_id || @unresolved_group,
          address: result["host_ip"],
          hostname: result["hostname"],
          mac: result["mac"]
        }
      end)
    )
  end
end
