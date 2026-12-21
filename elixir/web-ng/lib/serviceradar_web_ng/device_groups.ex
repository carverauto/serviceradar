defmodule ServiceRadarWebNG.DeviceGroups do
  @moduledoc """
  Device group tree and membership operations for the web UI and admin API.

  Every call takes the caller's scope; authorization is the core resources'
  policies (`Inventory.DeviceGroup` for the tree, `Device :assign_to_group`
  for membership). Group paths ("Region West / Site 12") are how people name
  groups in the UI and in CSV imports, so they are built here once.
  """

  use Boundary,
    top_level?: true,
    deps: [ServiceRadarWebNG.RBAC],
    exports: :all

  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadar.Inventory.DeviceGroups.Tree
  alias ServiceRadarWebNG.RBAC

  @path_separator " / "
  @assign_permission "devices.groups.assign"

  @type node_t :: %{
          id: String.t(),
          name: String.t(),
          desc: String.t() | nil,
          type: atom(),
          parent_id: String.t() | nil,
          path: String.t(),
          segments: [String.t()],
          depth: non_neg_integer(),
          member_count: non_neg_integer()
        }

  @doc """
  A display label per group id: its path, or, where several groups share the
  same path (a root named `A / B` and a group `B` under `A`), its path with
  each level quoted, which group names being unique keeps distinct.
  """
  @spec labels([node_t()]) :: %{String.t() => String.t()}
  def labels(nodes) do
    counts = Enum.frequencies_by(nodes, & &1.path)

    Map.new(nodes, fn node ->
      label =
        if counts[node.path] > 1,
          do: Enum.map_join(node.segments, @path_separator, &~s("#{&1}")),
          else: node.path

      {node.id, label}
    end)
  end

  @doc "`{label, id}` select options for every group, in tree order."
  @spec options([node_t()]) :: [{String.t(), String.t()}]
  def options(nodes) do
    labels = labels(nodes)
    Enum.map(nodes, &{Map.fetch!(labels, &1.id), &1.id})
  end

  @doc """
  Ids of the group and every group below it, following `parents` (group id to
  parent id).
  """
  @spec subtree_ids(%{String.t() => String.t() | nil}, String.t()) :: MapSet.t(String.t())
  def subtree_ids(parents, group_id), do: MapSet.new(AuthorizationContext.descendant_ids([group_id], parents))

  @doc """
  Every group, depth-first in name order, each with its full path, depth and
  member count. Groups whose parent is missing are listed as roots.
  """
  @spec list_tree(term()) :: {:ok, [node_t()]} | {:error, term()}
  def list_tree(scope) do
    DeviceGroup
    |> Ash.Query.for_read(:tree, %{}, scope: scope)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, groups} -> {:ok, groups |> with_member_counts() |> flatten()}
      {:error, _} = error -> error
    end
  end

  defp with_member_counts(groups) do
    counts = groups |> Enum.map(& &1.id) |> Tree.member_counts()
    Enum.map(groups, &Map.put(&1, :member_count, Map.get(counts, &1.id, 0)))
  end

  @doc """
  Pure: orders groups depth-first by name and annotates path and depth. Breaks
  on a revisited id, so stored cycles cannot loop; groups caught in a cycle are
  still listed (from their first member by name) so they can be repaired.
  """
  @spec flatten([map()]) :: [node_t()]
  def flatten(groups) do
    ids = MapSet.new(groups, & &1.id)
    children = Enum.group_by(groups, &parent_key(&1, ids))

    {nodes, seen} = walk(Map.get(children, :root, []), children, [], 0, MapSet.new())
    nodes ++ list_unreached(groups, children, seen)
  end

  defp list_unreached(groups, children, seen) do
    case groups |> Enum.reject(&MapSet.member?(seen, &1.id)) |> Enum.sort_by(&String.downcase(&1.name)) do
      [] ->
        []

      [first | _] ->
        {nodes, seen} = walk([first], children, [], 0, seen)
        nodes ++ list_unreached(groups, children, seen)
    end
  end

  defp parent_key(%{parent_id: nil}, _ids), do: :root

  defp parent_key(%{parent_id: parent_id}, ids), do: if(MapSet.member?(ids, parent_id), do: parent_id, else: :root)

  defp walk(groups, children, parent_segments, depth, seen) do
    groups
    |> Enum.sort_by(&String.downcase(&1.name))
    |> Enum.reduce({[], seen}, fn group, {acc, seen} ->
      if MapSet.member?(seen, group.id) do
        {acc, seen}
      else
        segments = parent_segments ++ [group.name]
        node = to_node(group, segments, depth)
        seen = MapSet.put(seen, group.id)
        {below, seen} = walk(Map.get(children, group.id, []), children, segments, depth + 1, seen)
        {acc ++ [node | below], seen}
      end
    end)
  end

  defp to_node(group, segments, depth) do
    %{
      id: group.id,
      name: group.name,
      desc: group.desc,
      type: group.type,
      parent_id: group.parent_id,
      path: Enum.join(segments, @path_separator),
      segments: segments,
      depth: depth,
      member_count: group.member_count
    }
  end

  @doc """
  Maps lowercase, normalized group paths to ids, for CSV import. Paths that
  more than one group answers to (names differing only in case, or a name
  containing `/`) map to `:ambiguous` instead of to one of them. A group whose
  path has an empty level (a name such as `a//b`) cannot be named by a path.
  """
  @spec ids_by_path([node_t()]) :: %{String.t() => String.t() | :ambiguous}
  def ids_by_path(nodes) do
    nodes
    |> Enum.group_by(&path_key(&1.path), & &1.id)
    |> Map.delete(nil)
    |> Map.new(fn
      {key, [id]} -> {key, id}
      {key, _ids} -> {key, :ambiguous}
    end)
  end

  @doc """
  The `ids_by_path/1` key a path (from the tree or `parse_paths/1`) is looked up
  by, or nil when a level is empty: such a path names no group.
  """
  @spec path_key(String.t()) :: String.t() | nil
  def path_key(path) do
    levels = path |> String.downcase() |> String.split("/") |> Enum.map(&String.trim/1)
    if "" in levels, do: nil, else: Enum.join(levels, @path_separator)
  end

  @doc """
  Splits a CSV `device_groups` cell into group paths. Several groups are
  separated by `;` or `|`; a path uses `/` between levels. Blank entries name no
  group. A path with an empty level (`Region//Gate`, `Region/`) is kept, and
  `path_key/1` gives it no key, so it is reported rather than resolved.
  """
  @spec parse_paths(String.t() | nil) :: [String.t()]
  def parse_paths(nil), do: []

  def parse_paths(cell) when is_binary(cell) do
    cell
    |> String.split(~r/[;|]/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&normalize_path/1)
    |> Enum.uniq()
  end

  defp normalize_path(path) do
    path
    |> String.split("/")
    |> Enum.map_join(@path_separator, &String.trim/1)
  end

  @spec create(term(), map()) :: {:ok, DeviceGroup.t()} | {:error, term()}
  def create(scope, attrs) do
    DeviceGroup
    |> Ash.Changeset.for_create(:create, attrs, scope: scope)
    |> Ash.create(scope: scope)
  end

  @spec get(term(), String.t()) :: {:ok, DeviceGroup.t()} | {:error, term()}
  def get(scope, id), do: Ash.get(DeviceGroup, id, scope: scope)

  @spec update(term(), String.t(), map()) :: {:ok, DeviceGroup.t()} | {:error, term()}
  def update(scope, id, attrs) do
    with {:ok, group} <- get(scope, id) do
      group
      |> Ash.Changeset.for_update(:update, attrs, scope: scope)
      |> Ash.update(scope: scope)
    end
  end

  @spec delete(term(), String.t()) :: :ok | {:error, term()}
  def delete(scope, id) do
    with {:ok, group} <- get(scope, id) do
      group
      |> Ash.Changeset.for_destroy(:destroy, %{}, scope: scope)
      |> Ash.destroy(scope: scope)
    end
  end

  @doc """
  Adds every device to every group in `add_ids` and removes it from every
  group in `remove_ids`, through `Device :assign_to_group`.

  `devices.groups.assign` is checked against the caller's current persisted
  authority first, not the permissions cached on a long-lived scope, so a
  revocation applies to an open page's next assignment.
  """
  @spec assign(term(), [String.t()], [String.t()], [String.t()]) ::
          {:ok, %{added: non_neg_integer(), removed: non_neg_integer()}} | {:error, term()}
  def assign(scope, device_uids, add_ids, remove_ids) do
    with {:ok, scope} <- RBAC.authorize_current(scope, [@assign_permission]) do
      Device
      |> Ash.ActionInput.for_action(
        :assign_to_group,
        %{device_uids: device_uids, add_group_ids: add_ids, remove_group_ids: remove_ids},
        scope: scope
      )
      |> Ash.run_action(scope: scope)
    end
  end
end
