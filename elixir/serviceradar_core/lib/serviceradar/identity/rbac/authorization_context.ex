defmodule ServiceRadar.Identity.RBAC.AuthorizationContext do
  @moduledoc """
  What a user is authorized to do, as cached by `ServiceRadar.Identity.RBAC`.

    * `permissions` - the fleet-wide permission keys (union of the base role
      profile and every user group's profile)
    * `device_group_ids` - for each scopable key, the device group ids the user
      holds a device group grant for, expanded to every descendant group

  Grants only ever widen access: a key present in `permissions` already holds
  for every device, and `device_group_ids` matters only to checks that fall
  back to it (`ServiceRadar.Policies.Checks.GrantedDeviceGroup`).
  """

  @scopable_permissions [
    "devices.update",
    "devices.cameras.view",
    "devices.cameras.recordings.view",
    "devices.cameras.ptz.control"
  ]

  defstruct permissions: MapSet.new(), device_group_ids: %{}

  @type t :: %__MODULE__{
          permissions: MapSet.t(String.t()),
          device_group_ids: %{optional(String.t()) => [String.t()]}
        }

  @doc "The permission keys a device group grant may confer."
  @spec scopable_permissions() :: [String.t()]
  def scopable_permissions, do: @scopable_permissions

  @spec scopable?(String.t()) :: boolean()
  def scopable?(key), do: key in @scopable_permissions

  @doc "Granted device group ids for `key`, descendants included."
  @spec device_group_ids(t(), String.t()) :: [String.t()]
  def device_group_ids(%__MODULE__{device_group_ids: ids}, key) when is_binary(key),
    do: Map.get(ids, key, [])

  @doc """
  Expands grants over the device group tree.

  `grants` are `{device_group_id, [permission_key]}` pairs; `parents` maps every
  device group id to its parent id (nil for a root). The result maps each
  scopable key to the sorted, unique ids of every granted group and all of its
  descendants. Non-scopable keys are dropped, so a stray key can never reach a
  policy.
  """
  @spec expand([{String.t(), [String.t()]}], %{optional(String.t()) => String.t() | nil}) ::
          %{optional(String.t()) => [String.t()]}
  def expand(grants, parents) when is_list(grants) and is_map(parents) do
    children = children_index(parents)

    grants
    |> Enum.flat_map(fn {group_id, keys} ->
      for key <- keys, scopable?(key), do: {key, group_id}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {key, roots} -> {key, subtree_ids(roots, children)} end)
  end

  @doc """
  The sorted, unique ids of `roots` and every group below them, where `parents`
  maps each device group id to its parent id. A cycle in stored data ends the
  walk instead of looping.
  """
  @spec descendant_ids([String.t()], %{optional(String.t()) => String.t() | nil}) :: [String.t()]
  def descendant_ids(roots, parents) when is_list(roots) and is_map(parents),
    do: subtree_ids(roots, children_index(parents))

  defp children_index(parents) do
    Enum.reduce(parents, %{}, fn
      {_id, nil}, acc -> acc
      {id, parent_id}, acc -> Map.update(acc, parent_id, [id], &[id | &1])
    end)
  end

  # Breadth-first walk with a visited set, so a cycle in stored data terminates.
  defp subtree_ids(roots, children) do
    roots
    |> walk(children, MapSet.new())
    |> Enum.sort()
  end

  defp walk([], _children, visited), do: visited

  defp walk([id | rest], children, visited) do
    if MapSet.member?(visited, id) do
      walk(rest, children, visited)
    else
      walk(Map.get(children, id, []) ++ rest, children, MapSet.put(visited, id))
    end
  end
end
