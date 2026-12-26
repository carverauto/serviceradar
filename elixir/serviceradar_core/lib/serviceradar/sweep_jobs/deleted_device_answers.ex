defmodule ServiceRadar.SweepJobs.DeletedDeviceAnswers do
  @moduledoc false
  # Sweep results whose address answered and resolved to a device, recorded as sightings when an
  # operator deleted that device. The caller passes answering results only, and nothing is
  # recorded without a resolved sweep group. Each answer carries the time the sweep reports for
  # it, or nil.

  alias ServiceRadar.Inventory.DeletedDeviceSightings

  @spec record([{String.t(), map(), DateTime.t() | nil}], String.t() | nil) :: :ok
  def record(_answers, nil), do: :ok

  def record(answers, sweep_group_id) do
    DeletedDeviceSightings.record(
      :sweep,
      Enum.map(answers, fn {device_uid, result, observed_at} ->
        %{
          device_uid: device_uid,
          observer_ref: sweep_group_id,
          address: result["host_ip"],
          hostname: result["hostname"],
          mac: result["mac"],
          observed_at: observed_at
        }
      end)
    )
  end
end
