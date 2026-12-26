defmodule ServiceRadar.SweepJobs.DeletedDeviceAnswers do
  @moduledoc false
  # Sweep results whose address answered and resolved to a device, recorded as sightings when an
  # operator deleted that device. The caller passes answering results only, and nothing is
  # recorded without a resolved sweep group.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  @spec record([{String.t(), map()}], String.t() | nil) :: :ok
  def record(_answers, nil), do: :ok

  def record(answers, sweep_group_id) do
    DeletedDeviceSightings.record(
      :sweep,
      Enum.map(answers, fn {device_uid, result} ->
        %{
          device_uid: device_uid,
          observer_ref: sweep_group_id,
          address: result["host_ip"],
          hostname: result["hostname"],
          mac: result["mac"]
        }
      end)
    )
  end
end
