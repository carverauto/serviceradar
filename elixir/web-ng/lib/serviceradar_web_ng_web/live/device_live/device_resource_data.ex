defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceResourceData do
  @moduledoc false

  alias ServiceRadar.Inventory.Device
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceFormData

  def load(scope, device_uid, include_deleted \\ true) do
    case Device.get_by_uid(device_uid, include_deleted, scope: scope) do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  def soft_delete(scope, device_uid, deleted_by) do
    with {:ok, device} <- load(scope, device_uid) do
      Device.soft_delete(device, "ui_delete", deleted_by, scope: scope)
    end
  end

  def update(scope, device_uid, params) do
    attrs =
      %{
        hostname: params["hostname"],
        ip: params["ip"],
        vendor_name: params["vendor_name"],
        model: params["model"],
        is_managed: DeviceFormData.parse_bool(params["is_managed"]),
        is_trusted: DeviceFormData.parse_bool(params["is_trusted"]),
        tags: DeviceFormData.parse_tags(params["tags"])
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
      |> Map.new()

    with {:ok, device} <- load(scope, device_uid, false) do
      device
      |> Ash.Changeset.for_update(:update, attrs)
      |> Ash.update(scope: scope)
    end
  end

  def set_active(scope, device_uid, active?) do
    with {:ok, device} <- load(scope, device_uid) do
      set_active_state(device, active?, scope)
    end
  end

  defp set_active_state(device, true, scope), do: Device.mark_active(device, scope: scope)
  defp set_active_state(device, false, scope), do: Device.mark_inactive(device, scope: scope)
end
