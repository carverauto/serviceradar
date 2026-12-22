defmodule ServiceRadar.Dashboards.Checks.FolderGrant do
  @moduledoc """
  Folder-inherited access, the second half of the dashboard access predicate.

  A folder grant stops at private folders, including the granted folder itself.
  The recursive walk lives in `platform.dashboard_folders_granted_to/2` (see the
  `add_dashboard_catalog` migration), because Ash expressions cannot recurse.
  Every expression here calls it as an uncorrelated `IN (SELECT ...)`, which
  Postgres evaluates once per query rather than once per row.

  Folder grants extend only `:shared` dashboards. A private dashboard stays with
  its owner (and administrative bypass) wherever it is filed, and a public one
  needs no grant.
  """

  import Ash.Expr

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Repo

  @doc "A shared dashboard reachable through a folder grant of at least `access`."
  def dashboard(actor_id, access) do
    edit_only? = access == :edit

    expr(
      visibility == :shared and not is_nil(folder_id) and
        fragment(
          "? IN (SELECT platform.dashboard_folders_granted_to(?, ?))",
          folder_id,
          type(^actor_id, :uuid),
          ^edit_only?
        )
    )
  end

  @doc "As `dashboard/2`, for a resource whose parent is an authored dashboard."
  def parent_dashboard(actor_id, access) do
    edit_only? = access == :edit

    expr(
      dashboard.visibility == :shared and not is_nil(dashboard.folder_id) and
        fragment(
          "? IN (SELECT platform.dashboard_folders_granted_to(?, ?))",
          dashboard.folder_id,
          type(^actor_id, :uuid),
          ^edit_only?
        )
    )
  end

  @doc "As `dashboard/2`, for a resource whose parent is a package instance."
  def parent_instance(actor_id, access) do
    edit_only? = access == :edit

    expr(
      dashboard_instance.visibility == :shared and not is_nil(dashboard_instance.folder_id) and
        fragment(
          "? IN (SELECT platform.dashboard_folders_granted_to(?, ?))",
          dashboard_instance.folder_id,
          type(^actor_id, :uuid),
          ^edit_only?
        )
    )
  end

  @doc "Folders the actor may list: owned, public, or reached by a grant."
  def folder_visible(actor_id) do
    expr(
      fragment(
        "? IN (SELECT platform.dashboard_folders_visible_to(?))",
        id,
        type(^actor_id, :uuid)
      )
    )
  end

  @doc "Folders the actor may edit: owned, or reached by an edit grant."
  def folder_editable(actor_id) do
    expr(
      owner_id == ^actor_id or
        fragment(
          "? IN (SELECT platform.dashboard_folders_granted_to(?, ?))",
          id,
          type(^actor_id, :uuid),
          true
        )
    )
  end

  @doc "A folder grant whose folder the actor may edit."
  def grant_folder_editable(actor_id) do
    expr(
      folder.owner_id == ^actor_id or
        fragment(
          "? IN (SELECT platform.dashboard_folders_granted_to(?, ?))",
          folder_id,
          type(^actor_id, :uuid),
          true
        )
    )
  end

  @doc """
  Items listed at the catalog root for this actor: those with no folder, and
  those whose folder the actor cannot list, so a dashboard shared with someone
  is never stranded inside a folder they cannot open.
  """
  def at_root(:folder_id, actor_id) do
    expr(
      is_nil(folder_id) or
        fragment(
          "NOT (? IN (SELECT platform.dashboard_folders_visible_to(?)))",
          folder_id,
          type(^actor_id, :uuid)
        )
    )
  end

  def at_root(:parent_id, actor_id) do
    expr(
      is_nil(parent_id) or
        fragment(
          "NOT (? IN (SELECT platform.dashboard_folders_visible_to(?)))",
          parent_id,
          type(^actor_id, :uuid)
        )
    )
  end

  @doc """
  Whether `folder_id` lies in the actor's folder-granted set at `access`.

  For SimpleChecks, which run before a row exists and cannot use a filter.
  """
  @spec granted?(term(), term(), :view | :edit) :: boolean()
  def granted?(actor_id, folder_id, access) do
    with {:ok, actor_uuid} <- Ecto.UUID.dump(to_string(actor_id)),
         {:ok, folder_uuid} <- Ecto.UUID.dump(to_string(folder_id)) do
      sql = """
      SELECT EXISTS (
        SELECT 1 FROM platform.dashboard_folders_granted_to($1, $2) AS g(id) WHERE g.id = $3
      )
      """

      case SQL.query(Repo, sql, [actor_uuid, access == :edit, folder_uuid]) do
        {:ok, %{rows: [[true]]}} -> true
        _ -> false
      end
    else
      _ -> false
    end
  end

  @doc """
  Whether a grant to `group_id` on `folder_id` or an ancestor reaches
  `folder_id`. Like `dashboard_folders_granted_to/2`, the walk stops at a
  private folder, so a grant above one reaches nothing below it.
  """
  @spec group_granted?(term(), term()) :: boolean()
  def group_granted?(group_id, folder_id) do
    with {:ok, group_uuid} <- Ecto.UUID.dump(to_string(group_id)),
         {:ok, folder_uuid} <- Ecto.UUID.dump(to_string(folder_id)) do
      sql = """
      WITH RECURSIVE chain(id, parent_id) AS (
        SELECT f.id, f.parent_id FROM platform.dashboard_folders f
        WHERE f.id = $2 AND f.visibility <> 'private'
        UNION ALL
        SELECT p.id, p.parent_id FROM platform.dashboard_folders p
        JOIN chain ON p.id = chain.parent_id
        WHERE p.visibility <> 'private'
      )
      SELECT EXISTS (
        SELECT 1 FROM platform.dashboard_folder_access_grants g
        JOIN chain ON g.folder_id = chain.id
        WHERE g.subject_type = 'group' AND g.subject_group_id = $1
      )
      """

      case SQL.query(Repo, sql, [group_uuid, folder_uuid]) do
        {:ok, %{rows: [[true]]}} -> true
        _ -> false
      end
    else
      _ -> false
    end
  end
end
