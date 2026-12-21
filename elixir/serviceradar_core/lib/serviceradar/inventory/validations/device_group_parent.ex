defmodule ServiceRadar.Inventory.Validations.DeviceGroupParent do
  @moduledoc """
  Refuses to move a device group under itself or under one of its descendants.

  The device group tree is what grants expand over, so a cycle would make a
  grant cover an unbounded set and make the tree unrenderable. The check reads
  the stored tree, so it needs the group being moved: a query-based bulk move,
  which has no record to read, is refused rather than allowed unchecked.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Inventory.DeviceGroups.Tree

  @impl true
  def validate(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :parent_id) do
      check(changeset.data, new_parent_id(changeset))
    else
      :ok
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp check(_group, nil), do: :ok

  defp check(%{id: id}, parent_id) when is_binary(id) and is_binary(parent_id) do
    if Tree.in_subtree?(parent_id, id) do
      {:error, field: :parent_id, message: "cannot be the group itself or one of its descendants"}
    else
      :ok
    end
  end

  defp check(_group, _parent_id) do
    {:error, field: :parent_id, message: "can only be changed on one device group at a time"}
  end

  # An atomic update carries the accepted input in `atomics`, a non-atomic one in
  # `attributes`; read whichever holds it.
  defp new_parent_id(changeset) do
    case Keyword.fetch(changeset.atomics, :parent_id) do
      {:ok, value} when is_binary(value) or is_nil(value) -> value
      {:ok, _expression} -> :unknown
      :error -> Ash.Changeset.get_attribute(changeset, :parent_id)
    end
  end
end
