defmodule ServiceRadarWebNG.Devices.Restore do
  @moduledoc """
  An operator restore of a deleted device, shared by the device page, "Deleted, still seen" and
  the API.

  A retained tombstone (`Device.retained_reasons/0`) is restored too, and so are the device's
  cameras that its deletion retired (an operator-removed camera stays removed). Gateway and sweep
  restores never reactivate cameras.
  """

  alias Ash.Error.Invalid
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Camera.Lifecycle, as: CameraLifecycle
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub

  require Ash.Query

  @spec restore(map(), String.t()) :: :ok | {:error, term()}
  def restore(scope, device_uid) do
    with :ok <- restore_device(scope, device_uid),
         {:ok, _reactivated} <- CameraLifecycle.reactivate_device_cameras(device_uid, scope: scope) do
      :ok
    end
  end

  defp restore_device(scope, device_uid) do
    with {:ok, device} <- load(scope, device_uid),
         {:ok, _} <- Device.restore(device, %{allow_retained: true}, scope: scope) do
      :ok
    else
      {:error, %Invalid{} = error} ->
        if stale_record_error?(error), do: force_restore(scope, device_uid), else: {:error, error}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp load(scope, device_uid) do
    case Device.get_by_uid(device_uid, true, scope: scope) do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  defp stale_record_error?(%Invalid{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))
  end

  defp stale_record_error?(_), do: false

  defp force_restore(scope, device_uid) do
    query =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(uid == ^device_uid)

    case Ash.bulk_update(query, :restore, %{allow_retained: true},
           scope: scope,
           return_errors?: true,
           return_records?: false
         ) do
      %Ash.BulkResult{status: :success} ->
        # A bulk update sends no notifications.
        NotificationQueue.after_commit(fn -> DevicePubSub.broadcast_invalidated([device_uid]) end)
        :ok

      %Ash.BulkResult{status: :partial_success, errors: errors} ->
        {:error, List.first(errors) || :partial_failure}

      %Ash.BulkResult{status: :error, errors: errors} ->
        {:error, List.first(errors) || :bulk_update_failed}
    end
  end
end
