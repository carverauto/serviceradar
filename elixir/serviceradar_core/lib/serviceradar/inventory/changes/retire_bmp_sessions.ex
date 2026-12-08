defmodule ServiceRadar.Inventory.Changes.RetireBmpSessions do
  @moduledoc """
  Ash change that updates `platform.bmp_peer_sessions` after a device is
  soft-deleted: genuine deletions retire the device's sessions, while merge
  tombstones (`deleted_reason: "merged"`) re-join them to the surviving device
  after commit.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.Repo

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn _changeset, result ->
      case result do
        {:ok, %Device{uid: uid, deleted_reason: deleted_reason} = record}
        when is_binary(uid) and uid != "" ->
          handle_soft_deleted_devices([uid], deleted_reason)
          {:ok, record}

        other ->
          other
      end
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @doc false
  @spec handle_soft_deleted_devices([String.t()] | nil, String.t() | nil) :: :ok
  def handle_soft_deleted_devices(device_uids, "merged") do
    if Process.whereis(Repo) != nil do
      NotificationQueue.after_commit(fn ->
        case device_uids do
          uids when is_list(uids) -> _ = Joiner.reconcile_for_devices(uids)
          nil -> _ = Joiner.reconcile_unmatched()
        end
      end)
    end

    :ok
  end

  def handle_soft_deleted_devices(device_uids, _deleted_reason) do
    if Process.whereis(Repo) != nil do
      NotificationQueue.after_commit(fn ->
        _ = Projector.retire_sessions_for_deleted_devices(device_uids)
      end)
    end

    :ok
  end
end
