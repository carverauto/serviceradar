defmodule ServiceRadar.Inventory.DeviceGroups.Assignment do
  @moduledoc """
  Implements `Device :assign_to_group`: adds devices to and removes them from
  device groups, in bulk, in one transaction.

  The action itself is authorized by the fleet-wide `devices.groups.assign`
  permission before this runs, so the writes here are plain inserts and
  deletes on the membership join. Every device and every group must exist; an
  unknown id fails the whole call rather than applying part of it. Adding an
  existing membership and removing a missing one are no-ops, so a retried call
  converges.

  Membership is not cached anywhere (grants cache group ids, and policies read
  memberships live), so no authorization cache is touched. Readers of current
  device state are hinted after commit, as for a bulk soft delete.
  """

  use Ash.Resource.Actions.Implementation

  import Ecto.Query, only: [from: 2]

  alias Ash.Error.Action.InvalidArgument
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Repo

  @insert_chunk 5_000

  @impl true
  def run(input, _opts, _context) do
    device_uids = Enum.uniq(input.arguments.device_uids || [])
    add_ids = Enum.uniq(input.arguments.add_group_ids || [])
    remove_ids = Enum.uniq(input.arguments.remove_group_ids || [])

    with :ok <- require_change(add_ids, remove_ids),
         {:ok, result} <- apply_in_transaction(device_uids, add_ids, remove_ids) do
      NotificationQueue.after_commit(fn -> DevicePubSub.broadcast_invalidated(device_uids) end)
      {:ok, result}
    end
  end

  defp require_change([], []) do
    {:error,
     InvalidArgument.exception(
       field: :add_group_ids,
       message: "add_group_ids or remove_group_ids must name at least one group"
     )}
  end

  defp require_change(_add_ids, _remove_ids), do: :ok

  defp apply_in_transaction(device_uids, add_ids, remove_ids) do
    Repo.transaction(fn ->
      with :ok <- require_known(:device_uids, device_uids, &known_device_uids/1),
           :ok <- require_known(:add_group_ids, add_ids, &known_group_ids/1),
           :ok <- require_known(:remove_group_ids, remove_ids, &known_group_ids/1) do
        removed = remove(device_uids, remove_ids)
        added = add(device_uids, add_ids)
        %{added: added, removed: removed}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp require_known(_field, [], _lookup), do: :ok

  defp require_known(field, ids, lookup) do
    known = MapSet.new(lookup.(ids))

    case Enum.reject(ids, &MapSet.member?(known, &1)) do
      [] ->
        :ok

      missing ->
        {:error,
         InvalidArgument.exception(
           field: field,
           message: "unknown: #{Enum.join(Enum.sort(missing), ", ")}"
         )}
    end
  end

  defp known_device_uids(uids) do
    Repo.all(from(d in "ocsf_devices", prefix: "platform", where: d.uid in ^uids, select: d.uid))
  end

  defp known_group_ids(ids) do
    Repo.all(
      from(g in "device_groups",
        prefix: "platform",
        where: g.id in type(^ids, {:array, Ecto.UUID}),
        select: type(g.id, Ecto.UUID)
      )
    )
  end

  defp remove(_device_uids, []), do: 0

  defp remove(device_uids, group_ids) do
    {count, _} =
      Repo.delete_all(
        from(m in DeviceGroupMembership,
          where: m.device_uid in ^device_uids and m.device_group_id in ^group_ids
        )
      )

    count
  end

  defp add(_device_uids, []), do: 0

  defp add(device_uids, group_ids) do
    now = DateTime.utc_now()

    rows =
      for uid <- device_uids, group_id <- group_ids do
        %{id: Ash.UUIDv7.generate(), device_uid: uid, device_group_id: group_id, inserted_at: now}
      end

    rows
    |> Enum.chunk_every(@insert_chunk)
    |> Enum.reduce(0, fn chunk, total ->
      {count, _} =
        Repo.insert_all(DeviceGroupMembership, chunk,
          on_conflict: :nothing,
          conflict_target: [:device_uid, :device_group_id],
          returning: false
        )

      total + count
    end)
  end
end
