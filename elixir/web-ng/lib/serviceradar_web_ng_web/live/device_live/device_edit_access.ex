defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceEditAccess do
  @moduledoc """
  Whether the current user may edit one device, and why not.

  Fleet-wide `devices.update` edits every device. A user whose write access
  comes only from device group grants edits the devices in their granted
  groups; for any other device the Edit control is shown disabled with the
  reason, so the boundary between readable and writable devices is visible.
  A user with neither keeps today's view: no Edit control.

  This mirrors the `Inventory.Device :update` policy for display only; saving
  is still authorized by that policy.
  """

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadarWebNG.RBAC

  require Ash.Query

  @key "devices.update"
  @outside_reason "This device is outside the device groups your user groups may edit. " <>
                    "Ask an administrator to add it to one of those groups."

  @type t :: %{can_edit: boolean(), show_disabled: boolean(), reason: String.t() | nil}

  @spec resolve(map() | nil, String.t()) :: t()
  def resolve(scope, device_uid) when is_binary(device_uid) do
    if RBAC.can?(scope, @key), do: allowed(), else: scoped(scope, device_uid, granted_ids(scope))
  end

  def resolve(_scope, _device_uid), do: hidden()

  @doc "Before the device is resolved (disconnected render): fleet-wide only."
  @spec fleet_wide(map() | nil) :: t()
  def fleet_wide(scope), do: if(RBAC.can?(scope, @key), do: allowed(), else: hidden())

  defp scoped(_scope, _device_uid, []), do: hidden()

  defp scoped(scope, device_uid, ids) do
    if member_of_any?(scope, device_uid, ids),
      do: allowed(),
      else: %{can_edit: false, show_disabled: true, reason: @outside_reason}
  end

  defp allowed, do: %{can_edit: true, show_disabled: false, reason: nil}
  defp hidden, do: %{can_edit: false, show_disabled: false, reason: nil}

  defp granted_ids(%{user: user}) when not is_nil(user), do: CoreRBAC.granted_device_group_ids(user, @key)

  defp granted_ids(_scope), do: []

  defp member_of_any?(scope, device_uid, ids) do
    DeviceGroupMembership
    |> Ash.Query.filter(device_uid == ^device_uid and device_group_id in ^ids)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end
end
