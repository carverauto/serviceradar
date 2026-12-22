defmodule ServiceRadar.Inventory.Validations.DeviceGroupDeletable do
  @moduledoc """
  Refuses to delete a device group that still has member devices or child
  groups.

  Deleting a group with members would silently drop those devices out of every
  grant that covered them through it; deleting one with children would orphan a
  subtree. Both must be undone explicitly first: remove the members, move or
  delete the children.
  """

  use Ash.Resource.Validation

  alias ServiceRadar.Inventory.DeviceGroups.Tree

  @impl true
  def validate(changeset, _opts, _context) do
    case changeset.data do
      %{id: id} when is_binary(id) -> check(id)
      _ -> {:error, field: :id, message: "device groups can only be deleted one at a time"}
    end
  end

  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp check(id) do
    cond do
      Tree.has_members?(id) ->
        {:error, field: :id, message: "still has member devices; remove them before deleting"}

      Tree.has_children?(id) ->
        {:error, field: :id, message: "still has child groups; move or delete them first"}

      true ->
        :ok
    end
  end
end
