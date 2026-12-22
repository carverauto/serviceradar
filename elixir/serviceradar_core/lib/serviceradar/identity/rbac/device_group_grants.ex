defmodule ServiceRadar.Identity.RBAC.DeviceGroupGrants do
  @moduledoc """
  Loads the device group grants that reach a user through user group
  membership, for `ServiceRadar.Identity.RBAC`'s authorization context.

  Two reads: the user's grants (`device_group_grants` joined to
  `user_group_memberships`), and, only when there is at least one grant, the
  device group tree, which `AuthorizationContext.expand/2` walks to add every
  descendant group. Reading the whole tree keeps the walk in one place; device
  groups are an administrative structure, not an inventory-sized table.
  """

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Repo

  require Logger

  @grants_sql """
  SELECT g.device_group_id::text, g.permissions
  FROM platform.device_group_grants g
  JOIN platform.user_group_memberships m ON m.group_id = g.user_group_id
  WHERE m.user_id = $1::uuid
  """

  @tree_sql "SELECT id::text, parent_id::text FROM platform.device_groups"

  @doc """
  Returns `{:ok, %{key => [device_group_id]}}` for the user, or `{:error, reason}`.
  """
  @spec load(String.t()) :: {:ok, %{optional(String.t()) => [String.t()]}} | {:error, term()}
  def load(user_id) when is_binary(user_id) do
    with {:ok, uuid} <- Ecto.UUID.dump(user_id),
         {:ok, %{rows: grant_rows}} <- Repo.query(@grants_sql, [uuid]) do
      expand(grant_rows)
    else
      :error -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  def load(_user_id), do: {:ok, %{}}

  defp expand([]), do: {:ok, %{}}

  defp expand(grant_rows) do
    case Repo.query(@tree_sql, []) do
      {:ok, %{rows: tree_rows}} ->
        grants = Enum.map(grant_rows, fn [group_id, keys] -> {group_id, keys || []} end)
        parents = Map.new(tree_rows, fn [id, parent_id] -> {id, parent_id} end)
        {:ok, AuthorizationContext.expand(grants, parents)}

      {:error, reason} ->
        Logger.warning("Device group tree read failed: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
