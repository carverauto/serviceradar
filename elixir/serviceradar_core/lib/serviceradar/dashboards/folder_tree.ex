defmodule ServiceRadar.Dashboards.FolderTree do
  @moduledoc """
  Recursive reads over the dashboard folder tree.

  Ash expressions cannot recurse, so the walks the catalog needs (a folder's
  ancestor chain, a subtree, the emptiness check before delete) are single
  recursive CTEs here. These read structure only and apply no authorization:
  callers decide what the actor may see (normally by reading the returned ids
  back through `Folder` with the actor) before showing anything.

  The tree cannot hold a cycle (the `dashboard_folders_guard_cycle` trigger
  refuses one); the depth bound only stops a runaway walk if that guarantee were
  ever broken.
  """

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Repo

  @max_depth 1_000

  @type node_row :: %{
          id: String.t(),
          parent_id: String.t() | nil,
          name: String.t(),
          slug: String.t(),
          variables: map(),
          depth: non_neg_integer()
        }

  @doc """
  Ancestor chains for each folder id, nearest first: `[self, parent, ...root]`.

  Returns `%{folder_id => chain}`; an id that does not exist is absent.
  """
  @spec chains([String.t()]) :: %{String.t() => [node_row()]}
  def chains(folder_ids) do
    ids = folder_ids |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      sql = """
      WITH RECURSIVE chain AS (
        SELECT f.id AS start_id, f.id, f.parent_id, f.name, f.slug, f.variables, 0 AS depth
        FROM platform.dashboard_folders f
        WHERE f.id = ANY($1::uuid[])
        UNION ALL
        SELECT c.start_id, p.id, p.parent_id, p.name, p.slug, p.variables, c.depth + 1
        FROM platform.dashboard_folders p
        JOIN chain c ON p.id = c.parent_id
        WHERE c.depth < #{@max_depth}
      )
      SELECT start_id, id, parent_id, name, slug, variables, depth
      FROM chain
      ORDER BY start_id, depth
      """

      sql
      |> query!([Enum.map(ids, &dump!/1)])
      |> Enum.group_by(fn [start_id | _] -> load(start_id) end, &chain_row/1)
    end
  end

  @doc "Ids of `folder_id` and every folder above it, nearest first."
  @spec ancestor_ids(String.t() | nil) :: [String.t()]
  def ancestor_ids(nil), do: []

  def ancestor_ids(folder_id) do
    folder_id = to_string(folder_id)

    [folder_id]
    |> chains()
    |> Map.get(folder_id, [])
    |> Enum.map(& &1.id)
  end

  @doc "Whether `ancestor_id` is `folder_id` or lies above it."
  @spec ancestor_or_self?(String.t(), String.t()) :: boolean()
  def ancestor_or_self?(ancestor_id, folder_id) do
    to_string(ancestor_id) in ancestor_ids(folder_id)
  end

  @doc """
  `folder_id` and every folder below it, parents before children.
  """
  @spec subtree(String.t()) :: [node_row()]
  def subtree(folder_id) do
    sql = """
    WITH RECURSIVE tree AS (
      SELECT f.id, f.parent_id, f.name, f.slug, f.variables, f.position, f.visibility, 0 AS depth
      FROM platform.dashboard_folders f
      WHERE f.id = $1
      UNION ALL
      SELECT c.id, c.parent_id, c.name, c.slug, c.variables, c.position, c.visibility, t.depth + 1
      FROM platform.dashboard_folders c
      JOIN tree t ON c.parent_id = t.id
      WHERE t.depth < #{@max_depth}
    )
    SELECT id, parent_id, name, slug, variables, position, visibility, depth
    FROM tree
    ORDER BY depth, position, name
    """

    sql
    |> query!([dump!(folder_id)])
    |> Enum.map(fn [id, parent_id, name, slug, variables, position, visibility, depth] ->
      %{
        id: load(id),
        parent_id: load(parent_id),
        name: name,
        slug: slug,
        variables: variables || %{},
        position: position,
        visibility: visibility,
        depth: depth
      }
    end)
  end

  @doc "Whether a folder holds no folders and no dashboards of either kind."
  @spec empty?(String.t()) :: boolean()
  def empty?(folder_id) do
    sql = """
    SELECT NOT EXISTS (SELECT 1 FROM platform.dashboard_folders WHERE parent_id = $1)
       AND NOT EXISTS (SELECT 1 FROM platform.authored_dashboards WHERE folder_id = $1)
       AND NOT EXISTS (SELECT 1 FROM platform.dashboard_instances WHERE folder_id = $1)
    """

    [[empty?]] = query!(sql, [dump!(folder_id)])
    empty?
  end

  @doc "The position after the last sibling under `parent_id` (nil for the root)."
  @spec next_position(String.t() | nil) :: integer()
  def next_position(parent_id) do
    {sql, params} =
      case parent_id do
        nil ->
          {"SELECT COALESCE(MAX(position) + 1, 0) FROM platform.dashboard_folders WHERE parent_id IS NULL",
           []}

        id ->
          {"SELECT COALESCE(MAX(position) + 1, 0) FROM platform.dashboard_folders WHERE parent_id = $1",
           [dump!(id)]}
      end

    [[position]] = query!(sql, params)
    position
  end

  defp chain_row([_start_id, id, parent_id, name, slug, variables, depth]) do
    %{
      id: load(id),
      parent_id: load(parent_id),
      name: name,
      slug: slug,
      variables: variables || %{},
      depth: depth
    }
  end

  defp query!(sql, params) do
    %{rows: rows} = SQL.query!(Repo, sql, params)
    rows
  end

  defp dump!(id), do: Ecto.UUID.dump!(to_string(id))

  defp load(nil), do: nil
  defp load(binary), do: Ecto.UUID.load!(binary)
end
