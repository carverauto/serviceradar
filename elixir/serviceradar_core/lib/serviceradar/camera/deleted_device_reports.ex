defmodule ServiceRadar.Camera.DeletedDeviceReports do
  @moduledoc false
  # Cameras reported while `RetiredSourceObservation.screen/4` keeps them retired, recorded as
  # sightings when an operator deleted their device. The reference is the plugin assignment, or
  # the agent when the result carries no provenance. A failure is logged and never reaches the
  # ingest.

  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.DeletedDeviceSightings

  require Logger

  @unknown_observer "camera_inventory"

  @spec record(:device_deleted | {:observed_retired, String.t()}, map(), map()) :: :ok
  def record(screened, sighting, actor) do
    sighting = %{sighting | observer_ref: sighting.observer_ref || @unknown_observer}

    DeletedDeviceSightings.record(
      :camera,
      for(
        uid <- [sighting.device_uid | source_device_uids(screened, actor)],
        do: %{sighting | device_uid: uid}
      )
    )
  rescue
    error -> log_failure(Exception.message(error))
  end

  # The device the stored camera belongs to can differ from the one the report resolved to.
  defp source_device_uids({:observed_retired, source_id}, actor) do
    case Ash.get(Source, source_id, actor: actor) do
      {:ok, source} ->
        [source.device_uid]

      {:error, reason} ->
        log_failure("camera source #{source_id}: #{Exception.message(reason)}")
        []
    end
  end

  defp source_device_uids(:device_deleted, _actor), do: []

  defp log_failure(message) do
    Logger.warning("Could not record camera sightings of deleted devices: #{message}")
    :ok
  end
end
