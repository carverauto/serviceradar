defmodule ServiceRadar.Automation.Ansible.ExecutionTargetDeviceFence do
  @moduledoc """
  Serializes execution-target creation with device merges.

  An execution-target insert only takes the foreign key's `KEY SHARE` lock on
  its `platform.ocsf_devices` row, which does not conflict with the
  `FOR NO KEY UPDATE` lock a merge holds while it checks for in-flight
  executions and tombstones the source device. Launch persistence therefore
  takes the same `FOR NO KEY UPDATE` lock, in the same uid order as
  `MergeEngine`, and revalidates under it that every target device is live,
  every membership still resolves to the target's device, and no target device
  carries an active quarantine hold.

  Call it inside the launch persistence transaction, before any target row is
  written.
  """

  alias ServiceRadar.Repo

  @lock_devices_sql """
  SELECT uid, deleted_at IS NULL
  FROM platform.ocsf_devices
  WHERE uid = ANY($1::text[])
  ORDER BY uid
  FOR NO KEY UPDATE
  """

  @memberships_sql """
  SELECT id::text, canonical_device_uid
  FROM platform.ansible_awx_host_memberships
  WHERE id = ANY($1::text[]::uuid[])
  """

  @active_hold_sql """
  SELECT canonical_device_uid
  FROM platform.ansible_automation_target_holds
  WHERE canonical_device_uid = ANY($1::text[])
    AND active = true
  ORDER BY canonical_device_uid
  LIMIT 1
  """

  @spec lock_and_validate([map()]) :: :ok | {:error, term()}
  def lock_and_validate(targets) when is_list(targets) do
    device_uids = targets |> Enum.map(& &1.canonical_device_uid) |> Enum.uniq() |> Enum.sort()

    with :ok <- lock_live_devices(device_uids),
         :ok <- ensure_memberships_current(targets) do
      ensure_no_active_hold(device_uids)
    end
  end

  defp lock_live_devices(device_uids) do
    with {:ok, %{rows: rows}} <- Repo.query(@lock_devices_sql, [device_uids]) do
      live = for [uid, true] <- rows, into: MapSet.new(), do: uid

      case Enum.find(device_uids, &(not MapSet.member?(live, &1))) do
        nil -> :ok
        uid -> {:error, {:execution_target_device_not_live, uid}}
      end
    end
  end

  defp ensure_memberships_current(targets) do
    membership_ids = targets |> Enum.map(& &1.membership_id) |> Enum.uniq()

    with {:ok, %{rows: rows}} <- Repo.query(@memberships_sql, [membership_ids]) do
      owners = Map.new(rows, fn [id, device_uid] -> {id, device_uid} end)

      case Enum.find(targets, &(Map.get(owners, &1.membership_id) != &1.canonical_device_uid)) do
        nil -> :ok
        target -> {:error, {:execution_target_membership_moved, target.membership_id}}
      end
    end
  end

  defp ensure_no_active_hold(device_uids) do
    case Repo.query(@active_hold_sql, [device_uids]) do
      {:ok, %{rows: []}} -> :ok
      {:ok, %{rows: [[uid]]}} -> {:error, {:execution_target_device_held, uid}}
      {:error, _} = error -> error
    end
  end
end
