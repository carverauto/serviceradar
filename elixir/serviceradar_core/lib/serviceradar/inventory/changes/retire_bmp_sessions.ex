defmodule ServiceRadar.Inventory.Changes.RetireBmpSessions do
  @moduledoc """
  Ash change that retires `platform.bmp_peer_sessions` joined to a device after
  the device is soft-deleted, triggering egress stitch reconciliation if a BMP
  egress edge was retired.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.Repo

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, %Device{uid: uid} = record ->
      if is_binary(uid) and uid != "" and Process.whereis(Repo) != nil do
        _ = Projector.retire_sessions_for_deleted_devices([uid])
      end

      {:ok, record}
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
