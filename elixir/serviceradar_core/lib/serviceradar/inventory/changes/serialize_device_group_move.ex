defmodule ServiceRadar.Inventory.Changes.SerializeDeviceGroupMove do
  @moduledoc """
  Refuses to move a device group under itself or under one of its descendants,
  and serializes every move so two concurrent moves cannot together form a cycle.

  The device group tree is what grants expand over, so a cycle would make a
  grant cover an unbounded set and make the tree unrenderable. Two opposite
  moves (A under B, B under A) would each pass a check that cannot see the
  other's uncommitted row. When `parent_id` changes, this change takes one
  transaction-scoped advisory lock inside the action's transaction before
  reading the tree, so the second move waits for the first to commit and then
  sees its result.

  The lock is `pg_advisory_xact_lock`, released at commit or rollback. It must
  stay transaction-scoped: the Repo goes through PgBouncer in transaction mode,
  where a session-level lock could outlive the transaction on a pooled server
  connection.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Inventory.DeviceGroups.Tree
  alias ServiceRadar.Repo

  # First key of the two-int4 advisory lock form ("DGRP"); no other two-int4
  # lock uses this class.
  @lock_class 0x44475250

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :parent_id) do
      Ash.Changeset.before_action(changeset, &check_under_lock/1)
    else
      changeset
    end
  end

  defp check_under_lock(changeset) do
    Repo.query!("SELECT pg_advisory_xact_lock($1::int4, 0)", [@lock_class])

    case check(changeset.data.id, Ash.Changeset.get_attribute(changeset, :parent_id)) do
      :ok -> changeset
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp check(_id, nil), do: :ok

  defp check(id, parent_id) do
    if Tree.in_subtree?(parent_id, id) do
      {:error, field: :parent_id, message: "cannot be the group itself or one of its descendants"}
    else
      :ok
    end
  end
end
