defmodule ServiceRadarWebNG.Dashboards.Catalog do
  @moduledoc """
  Read side of the dashboard catalog (add-camera-walls-and-dashboard-catalog,
  dashboard-catalog spec): one folder level per request, breadcrumbs, folder
  templates offered at a folder, and paged search with folder paths.

  Nothing here loads the whole tree. A level is three bounded reads (child
  folders, authored dashboards, package instances); a path is one recursive
  query (`ServiceRadar.Dashboards.FolderTree`) plus one authorized read that
  drops the folders the viewer may not list, so a path never names a folder the
  viewer cannot see. Every dashboard and folder read runs with the viewer's
  scope, so resource policies decide what is returned.
  """

  import Ash.Expr, only: [ref: 1]

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.Checks.FolderGrant
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Identity.RBAC

  require Ash.Query

  @page_size 50
  @folder_page_size 200
  @live_statuses [:draft, :active]

  @type page :: %{entries: list(), page: non_neg_integer(), more?: boolean()}

  def page_size, do: @page_size

  @doc """
  Loads one catalog level. `folder_id` nil is the root.

  Options: `:page` (dashboards and packages page, default 0).
  Returns `{:error, :not_found}` for a folder the viewer may not list.
  """
  @spec level(term(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def level(scope, folder_id, opts \\ []) do
    page = Keyword.get(opts, :page, 0)

    with {:ok, folder} <- fetch_folder(scope, folder_id) do
      {:ok,
       %{
         folder: folder,
         breadcrumbs: breadcrumbs(scope, folder),
         folders: child_folders(scope, folder_id),
         authored: authored_page(scope, folder_id, page),
         packages: packages_page(scope, folder_id, page),
         templates: templates_at(scope, folder_id)
       }}
    end
  end

  @doc "A folder the viewer may list, or `{:error, :not_found}`; nil is the root."
  @spec fetch_folder(term(), String.t() | nil) :: {:ok, Folder.t() | nil} | {:error, :not_found}
  def fetch_folder(_scope, nil), do: {:ok, nil}

  def fetch_folder(scope, folder_id) when is_binary(folder_id) do
    with {:ok, uuid} <- Ecto.UUID.cast(folder_id),
         {:ok, %Folder{} = folder} <-
           Folder
           |> Ash.Query.for_read(:by_id, %{id: uuid})
           |> Ash.read_one(scope: scope) do
      {:ok, folder}
    else
      _ -> {:error, :not_found}
    end
  end

  def fetch_folder(_scope, _folder_id), do: {:error, :not_found}

  @doc "Visible ancestors of `folder` and the folder itself, root first."
  @spec breadcrumbs(term(), Folder.t() | nil) :: [%{id: String.t(), name: String.t()}]
  def breadcrumbs(_scope, nil), do: []

  def breadcrumbs(scope, %Folder{id: id}) do
    scope
    |> paths([id])
    |> Map.get(id, [])
  end

  @doc """
  Visible folder paths, root first, for each folder id: `%{id => [%{id, name}]}`.
  Folders the viewer may not list are left out of every path.
  """
  @spec paths(term(), [String.t() | nil]) :: %{String.t() => [map()]}
  def paths(scope, folder_ids) do
    chains = FolderTree.chains(folder_ids)
    visible = visible_ids(scope, chains |> Map.values() |> List.flatten() |> Enum.map(& &1.id))

    Map.new(chains, fn {id, chain} ->
      {id,
       chain
       |> Enum.reverse()
       |> Enum.filter(&MapSet.member?(visible, &1.id))
       |> Enum.map(&%{id: &1.id, name: &1.name})}
    end)
  end

  @doc "Child folders of `folder_id`, or the viewer's root-level folders."
  @spec child_folders(term(), String.t() | nil) :: [Folder.t()]
  def child_folders(scope, folder_id) do
    Folder
    |> Ash.Query.for_read(:read)
    |> placed_in(:parent_id, folder_id, scope)
    |> Ash.Query.sort(position: :asc, name: :asc)
    |> Ash.Query.limit(@folder_page_size)
    |> read(scope)
  end

  @doc "Authored dashboards filed directly in `folder_id` (nil: the root)."
  @spec authored_page(term(), String.t() | nil, non_neg_integer()) :: page()
  def authored_page(scope, folder_id, page) do
    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(status in ^@live_statuses)
    |> placed_in(:folder_id, folder_id, scope)
    |> Ash.Query.sort(updated_at: :desc, id: :asc)
    |> paged(page, scope)
  end

  @doc "Enabled package instances filed directly in `folder_id` (nil: the root)."
  @spec packages_page(term(), String.t() | nil, non_neg_integer()) :: page()
  def packages_page(scope, folder_id, page) do
    DashboardInstance
    |> Ash.Query.for_read(:enabled)
    |> Ash.Query.load(:dashboard_package)
    |> placed_in(:folder_id, folder_id, scope)
    |> Ash.Query.sort(is_default: :desc, name: :asc, id: :asc)
    |> paged(page, scope)
  end

  @doc """
  Folder templates offered at `folder_id`: templates filed at the root or in a
  strict ancestor of the folder, that the viewer may open. A template filed in
  the folder itself is listed there as an ordinary dashboard.
  """
  @spec templates_at(term(), String.t() | nil) :: [AuthoredDashboard.t()]
  def templates_at(_scope, nil), do: []

  def templates_at(scope, folder_id) do
    ancestors = folder_id |> FolderTree.ancestor_ids() |> Enum.drop(1)

    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(folder_template == true and status in ^@live_statuses)
    |> Ash.Query.filter(is_nil(folder_id) or folder_id in ^ancestors)
    |> Ash.Query.sort(title: :asc)
    |> Ash.Query.limit(@folder_page_size)
    |> read(scope)
  end

  @doc """
  Whether a template may be opened at `folder_id`: it is a template, and the
  folder is at or below the template's own folder.
  """
  @spec template_applies?(AuthoredDashboard.t(), String.t()) :: boolean()
  def template_applies?(%AuthoredDashboard{folder_template: true, folder_id: nil}, _folder_id), do: true

  def template_applies?(%AuthoredDashboard{folder_template: true, folder_id: own}, folder_id) do
    FolderTree.ancestor_or_self?(own, folder_id)
  end

  def template_applies?(_dashboard, _folder_id), do: false

  @doc """
  Loads `dashboard`'s inherited folder variables and describes where it renders.

  `requested_folder_id` (the `?folder=` of a template link) is honoured only for
  a folder template, at a folder the viewer may list that lies at or below the
  template's own folder; otherwise the dashboard renders at its own folder.
  Returns the dashboard with `resolved_folder_variables` loaded and a context
  `%{folder_id, path, template_at?}`.
  """
  @spec with_folder_variables(term(), AuthoredDashboard.t(), String.t() | nil) ::
          {AuthoredDashboard.t(), map()}
  def with_folder_variables(scope, %AuthoredDashboard{} = dashboard, requested_folder_id) do
    at_folder_id = template_folder(scope, dashboard, requested_folder_id)
    folder_id = at_folder_id || dashboard.folder_id

    dashboard =
      case Ash.load(dashboard, [resolved_folder_variables: %{at_folder_id: folder_id}], scope: scope) do
        {:ok, loaded} -> loaded
        {:error, _reason} -> dashboard
      end

    path = if folder_id, do: scope |> paths([folder_id]) |> Map.get(folder_id, []), else: []

    {dashboard, %{folder_id: folder_id, path: path, template_at?: not is_nil(at_folder_id)}}
  end

  defp template_folder(scope, dashboard, folder_id) when is_binary(folder_id) and folder_id != "" do
    with {:ok, %Folder{id: id}} when id != dashboard.folder_id <- fetch_folder(scope, folder_id),
         true <- template_applies?(dashboard, id) do
      id
    else
      _ -> nil
    end
  end

  defp template_folder(_scope, _dashboard, _folder_id), do: nil

  @doc """
  Searches folders, authored dashboards and package instances the viewer can
  see, paged, each result carrying its visible folder path.
  """
  @spec search(term(), String.t(), non_neg_integer()) :: map()
  def search(scope, text, page \\ 0) do
    pattern = "%" <> escape_like(String.trim(text)) <> "%"

    folders =
      Folder
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(ilike(name, ^pattern) or ilike(slug, ^pattern))
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> paged(page, scope)

    authored =
      AuthoredDashboard
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(status in ^@live_statuses)
      |> Ash.Query.filter(ilike(title, ^pattern) or ilike(description, ^pattern) or ilike(slug, ^pattern))
      |> Ash.Query.sort(title: :asc, id: :asc)
      |> paged(page, scope)

    packages =
      DashboardInstance
      |> Ash.Query.for_read(:enabled)
      |> Ash.Query.load(:dashboard_package)
      |> Ash.Query.filter(ilike(name, ^pattern) or ilike(route_slug, ^pattern))
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> paged(page, scope)

    folder_ids =
      Enum.map(folders.entries, & &1.parent_id) ++
        Enum.map(authored.entries, & &1.folder_id) ++ Enum.map(packages.entries, & &1.folder_id)

    %{
      folders: folders,
      authored: authored,
      packages: packages,
      paths: paths(scope, folder_ids),
      more?: folders.more? or authored.more? or packages.more?
    }
  end

  @doc "Folders matching `text` for the move picker, with their paths."
  @spec folder_choices(term(), String.t()) :: [%{id: String.t(), name: String.t(), path: [map()]}]
  def folder_choices(scope, text) do
    pattern = "%" <> escape_like(String.trim(text || "")) <> "%"

    folders =
      Folder
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(ilike(name, ^pattern))
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> Ash.Query.limit(25)
      |> read(scope)

    paths = paths(scope, Enum.map(folders, & &1.id))
    Enum.map(folders, &%{id: &1.id, name: &1.name, path: Map.get(paths, &1.id, [])})
  end

  @doc "Whether the viewer may list every folder (administrative bypass)."
  @spec view_all_folders?(term()) :: boolean()
  def view_all_folders?(scope) do
    holds?(scope, "analytics.dashboards.view_all") or holds?(scope, "dashboards.packages.view_all")
  end

  # The scope's cached permissions, as the resource policies see them.
  defp holds?(%{permissions: %MapSet{} = permissions}, key), do: RBAC.Catalog.holds?(permissions, key)
  defp holds?(%{user: user}, key) when not is_nil(user), do: RBAC.has_permission?(user, key)
  defp holds?(_scope, _key), do: false

  defp placed_in(query, field, nil, scope) do
    case {view_all_folders?(scope), actor_id(scope)} do
      {false, actor_id} when is_binary(actor_id) ->
        Ash.Query.filter(query, ^FolderGrant.at_root(field, actor_id))

      _ ->
        Ash.Query.filter(query, is_nil(^ref(field)))
    end
  end

  defp placed_in(query, field, folder_id, _scope) do
    Ash.Query.filter(query, ^ref(field) == ^folder_id)
  end

  defp visible_ids(_scope, []), do: MapSet.new()

  defp visible_ids(scope, ids) do
    Folder
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id in ^Enum.uniq(ids))
    |> Ash.Query.select([:id])
    |> read(scope)
    |> MapSet.new(& &1.id)
  end

  defp paged(query, page, scope) do
    page = max(page, 0)

    entries =
      query
      |> Ash.Query.offset(page * @page_size)
      |> Ash.Query.limit(@page_size + 1)
      |> read(scope)

    %{entries: Enum.take(entries, @page_size), page: page, more?: length(entries) > @page_size}
  end

  defp read(query, scope) do
    case Ash.read(query, scope: scope) do
      {:ok, records} -> records
      {:error, _reason} -> []
    end
  end

  defp actor_id(%{user: %{id: id}}) when not is_nil(id), do: to_string(id)
  defp actor_id(_scope), do: nil

  defp escape_like(text) do
    String.replace(text, ~r/[\\%_]/, fn char -> "\\" <> char end)
  end
end
