defmodule ServiceRadar.Camera.RetiredSourceObservation do
  @moduledoc """
  Keeps camera ingest from reviving a deleted or removed camera (OpenSpec
  `add-camera-walls-and-dashboard-catalog`, design D2 writer 2).

  `ServiceRadar.Camera.InventoryIngestor` asks `screen/4` about each descriptor
  before it syncs the camera's device:

    * a source retired as `device_deleted` or `operator_removed` only records that
      its vendor still reports it (`Source :observe_retired`). Its device and its
      source fields stay as they are, so the deletion holds;
    * a source whose device is soft-deleted (a merge tombstone is not a deletion)
      is retired as `device_deleted` if it is not retired yet, and is then
      observed the same way;
    * a descriptor with no source yet whose device is soft-deleted skips the
      device sync (`:device_deleted`); `settle/4` retires the source the ingestor
      then creates, so the camera's identity is kept without reviving the device;
    * anything else proceeds (`:live`).

  After the source upsert, `settle/4` reactivates a source the vendor reports
  again: a missing one, or one retired as `vendor_removed`.
  """

  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.Device

  require Ash.Query

  @held_reasons ["device_deleted", "operator_removed"]

  @type screen_result ::
          :live | :device_deleted | {:observed_retired, String.t()} | {:error, term()}

  @doc """
  Screens one descriptor, identified by `{vendor, vendor_camera_id}` and the
  device uid it resolved to.
  """
  @spec screen({String.t() | nil, String.t() | nil}, String.t() | nil, DateTime.t(), map()) ::
          screen_result()
  def screen({vendor, vendor_camera_id}, device_uid, observed_at, actor)
      when is_binary(vendor) and is_binary(vendor_camera_id) do
    with {:ok, source} <- find_source(vendor, vendor_camera_id, actor) do
      screen_source(source, device_uid, observed_at, actor)
    end
  end

  def screen(_identity, _device_uid, _observed_at, _actor), do: :live

  @doc """
  Settles the lifecycle of the source the ingestor just upserted, given the
  `screen/4` result. A source that is not a `ServiceRadar.Camera.Source` (an
  injected upsert) is left alone.
  """
  @spec settle(:live | :device_deleted, term(), DateTime.t(), map()) :: :ok | {:error, term()}
  def settle(:device_deleted, %Source{retired_at: nil} = source, observed_at, actor) do
    with {:ok, retired} <- retire(source, observed_at, actor),
         {:ok, _observed} <- observe(retired, observed_at, actor),
         do: :ok
  end

  def settle(:live, %Source{retired_reason: "vendor_removed"} = source, _observed_at, actor),
    do: reactivate(source, actor)

  def settle(:live, %Source{retired_at: nil, missing_since: %DateTime{}} = source, _at, actor),
    do: reactivate(source, actor)

  def settle(_screen, _source, _observed_at, _actor), do: :ok

  defp screen_source(nil, device_uid, _observed_at, actor) do
    if deleted_device?([device_uid], actor), do: :device_deleted, else: :live
  end

  defp screen_source(%Source{retired_reason: reason} = source, _uid, observed_at, actor)
       when reason in @held_reasons,
       do: observed(source, observed_at, actor)

  defp screen_source(%Source{} = source, device_uid, observed_at, actor) do
    if deleted_device?([source.device_uid, device_uid], actor),
      do: retire_and_observe(source, observed_at, actor),
      else: :live
  end

  defp retire_and_observe(%Source{retired_at: nil} = source, observed_at, actor) do
    with {:ok, retired} <- retire(source, observed_at, actor),
         do: observed(retired, observed_at, actor)
  end

  defp retire_and_observe(%Source{} = source, observed_at, actor),
    do: observed(source, observed_at, actor)

  defp observed(source, observed_at, actor) do
    with {:ok, observed} <- observe(source, observed_at, actor),
         do: {:observed_retired, observed.id}
  end

  defp retire(source, observed_at, actor) do
    update(
      source,
      :retire,
      %{reason: "device_deleted", changed_by: Lifecycle.label(actor), at: observed_at},
      actor
    )
  end

  defp observe(source, observed_at, actor) do
    update(
      source,
      :observe_retired,
      %{changed_by: Lifecycle.label(actor), at: observed_at},
      actor
    )
  end

  defp reactivate(source, actor) do
    args = %{changed_by: Lifecycle.label(actor), reason: "reported_again"}

    case update(source, :reactivate, args, actor) do
      {:ok, _source} -> :ok
      {:error, _} = error -> error
    end
  end

  defp update(source, action, args, actor) do
    source
    |> Ash.Changeset.for_update(action, args, actor: actor)
    |> Ash.update()
  end

  defp find_source(vendor, vendor_camera_id, actor) do
    Source
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(vendor == ^vendor and vendor_camera_id == ^vendor_camera_id)
    |> Ash.read_one()
  end

  # Whether any of the uids names a soft-deleted device. A merge tombstone is not
  # a deletion: the camera follows the merge, it is not removed.
  defp deleted_device?(uids, actor) do
    uids
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
    |> Enum.any?(fn uid ->
      case Device.get_by_uid(uid, true, actor: actor, not_found_error?: false) do
        {:ok, %Device{deleted_at: %DateTime{}, deleted_reason: reason}} -> reason != "merged"
        _live_missing_or_unreadable -> false
      end
    end)
  end
end
