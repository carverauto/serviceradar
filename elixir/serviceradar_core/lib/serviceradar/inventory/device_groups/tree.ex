defmodule ServiceRadar.Inventory.DeviceGroups.Tree do
  @moduledoc """
  Read-only queries over the device group tree (`device_groups.parent_id`).

  These read the stored tree directly because Ash expressions cannot recurse.
  Every query walks with `UNION`, not `UNION ALL`, so a cycle that somehow
  reached the table still terminates.
  """

  alias ServiceRadar.Repo

  @doc "True when `candidate_id` is `root_id` or one of its descendants."
  @spec in_subtree?(String.t(), String.t()) :: boolean()
  def in_subtree?(candidate_id, root_id) when is_binary(candidate_id) and is_binary(root_id) do
    sql = """
    WITH RECURSIVE subtree(id) AS (
      SELECT $1::uuid
      UNION
      SELECT child.id
      FROM platform.device_groups child
      JOIN subtree ON child.parent_id = subtree.id
    )
    SELECT EXISTS (SELECT 1 FROM subtree WHERE id = $2::uuid)
    """

    %{rows: [[found]]} = Repo.query!(sql, [dump(root_id), dump(candidate_id)])
    found
  end

  @doc "True when any device is a member of the group."
  @spec has_members?(String.t()) :: boolean()
  def has_members?(group_id) when is_binary(group_id) do
    exists?(
      "SELECT EXISTS (SELECT 1 FROM platform.device_group_memberships WHERE device_group_id = $1::uuid)",
      group_id
    )
  end

  @doc "True when the group has child groups."
  @spec has_children?(String.t()) :: boolean()
  def has_children?(group_id) when is_binary(group_id) do
    exists?(
      "SELECT EXISTS (SELECT 1 FROM platform.device_groups WHERE parent_id = $1::uuid)",
      group_id
    )
  end

  defp exists?(sql, group_id) do
    %{rows: [[found]]} = Repo.query!(sql, [dump(group_id)])
    found
  end

  defp dump(id), do: Ecto.UUID.dump!(id)
end
