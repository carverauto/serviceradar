defmodule ServiceRadarWebNG.Dashboards.Catalog do
  @moduledoc """
  Read side of the dashboard catalog (add-camera-walls-and-dashboard-catalog,
  dashboard-catalog spec): one folder level per request, breadcrumbs, folder
  templates offered at a folder, and paged search with folder paths.

  Level browsing pages child folders, authored dashboards, package instances
  and applicable templates separately. Paths filter the recursive results
  from `ServiceRadar.Dashboards.FolderTree` through an authorized folder read
  so they never name folders the viewer cannot see.

  A collection the viewer is not allowed to read is empty; any other failed
  read raises, so a caller never shows a failure as an empty folder.
  """

  import Ash.Expr, only: [expr: 1, ref: 1]

  alias Ash.Error.Forbidden
  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.Checks.FolderGrant
  alias ServiceRadar.Dashboards.Checks.SubjectGrant
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.Folder
  alias ServiceRadar.Dashboards.FolderTree
  alias ServiceRadar.Identity.RBAC

  require Ash.Query

  @page_size 50
  @choice_page_size 25
  @live_statuses [:draft, :active]

  @type page :: %{entries: list(), page: non_neg_integer(), more?: boolean()}

  def page_size, do: @page_size

  @doc """
  Loads one catalog level. `folder_id` nil is the root.

  Options: `:page` (the page of every collection at the level, default 0).
  Returns `{:error, :not_found}` for a folder the viewer may not list.
  """
  @spec level(term(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def level(scope, folder_id, opts \\ []) do
    page = Keyword.get(opts, :page, 0)

    with {:ok, folder} <- fetch_folder(scope, folder_id) do
      folder_id = folder && folder.id

      results =
        [
          {:folders, fn -> child_folders(scope, folder_id, page) end},
          {:authored, fn -> authored_page(scope, folder_id, page) end},
          {:packages, fn -> packages_page(scope, folder_id, page) end}
        ]
        |> maybe_add_folder_level_tasks(scope, folder, page)
        |> parallel()

      {:ok,
       %{
         folder: folder,
         breadcrumbs: Map.get(results, :breadcrumbs, []),
         folders: results.folders,
         authored: results.authored,
         packages: results.packages,
         templates: Map.get(results, :templates) || empty_page(page)
       }}
    end
  end

  defp maybe_add_folder_level_tasks(tasks, _scope, nil, _page), do: tasks

  defp maybe_add_folder_level_tasks(tasks, scope, %Folder{id: folder_id} = folder, page) do
    [
      {:breadcrumbs, fn -> breadcrumbs(scope, folder) end},
      {:templates, fn -> templates_at(scope, folder_id, page) end}
      | tasks
    ]
  end

  @doc """
  A folder the viewer may list; nil is the root. A folder that does not exist
  or that the viewer may not list is `{:error, :not_found}`; a failed read is
  its own error.
  """
  @spec fetch_folder(term(), String.t() | nil) :: {:ok, Folder.t() | nil} | {:error, term()}
  def fetch_folder(_scope, nil), do: {:ok, nil}

  def fetch_folder(scope, folder_id) when is_binary(folder_id) do
    case Ecto.UUID.cast(folder_id) do
      {:ok, uuid} ->
        Folder
        |> Ash.Query.for_read(:by_id, %{id: uuid})
        |> Ash.read_one(scope: scope)
        |> case do
          {:ok, %Folder{} = folder} -> {:ok, folder}
          {:ok, nil} -> {:error, :not_found}
          {:error, %Forbidden{}} -> {:error, :not_found}
          {:error, reason} -> {:error, reason}
        end

      :error ->
        {:error, :not_found}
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
  @spec child_folders(term(), String.t() | nil, non_neg_integer()) :: page()
  def child_folders(scope, folder_id, page) do
    Folder
    |> Ash.Query.for_read(:read)
    |> placed_in(:parent_id, folder_id, scope)
    |> Ash.Query.sort(position: :asc, name: :asc, id: :asc)
    |> paged(page, scope)
  end

  @doc """
  One page of the viewer's favorites: live authored dashboards with an id in
  `authored_ids` and enabled package instances with a route slug in `slugs`,
  each by title.
  """
  @spec favorites(term(), [String.t()], [String.t()], non_neg_integer()) :: %{authored: page(), packages: page()}
  def favorites(scope, authored_ids, slugs, page) do
    page = max(page, 0)

    results =
      []
      |> maybe_add_task(:authored, authored_ids != [], fn -> favorite_authored_page(scope, authored_ids, page) end)
      |> maybe_add_task(:packages, slugs != [], fn -> favorite_packages_page(scope, slugs, page) end)
      |> parallel()

    %{
      authored: Map.get(results, :authored) || empty_page(page),
      packages: Map.get(results, :packages) || empty_page(page)
    }
  end

  defp favorite_authored_page(scope, authored_ids, page) do
    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id in ^authored_ids and status != :archived)
    |> Ash.Query.sort(title: :asc, id: :asc)
    |> paged(page, scope)
  end

  defp favorite_packages_page(scope, slugs, page) do
    DashboardInstance
    |> Ash.Query.for_read(:enabled)
    |> Ash.Query.filter(route_slug in ^slugs)
    |> Ash.Query.load(:dashboard_package)
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> paged(page, scope)
  end

  @doc "Live authored dashboards shown at this level. For the root (nil), see `FolderGrant.at_root/2`."
  @spec authored_page(term(), String.t() | nil, non_neg_integer()) :: page()
  def authored_page(scope, folder_id, page) do
    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(status in ^@live_statuses)
    |> placed_in(:folder_id, folder_id, scope)
    |> Ash.Query.sort(updated_at: :desc, id: :asc)
    |> paged(page, scope)
  end

  @doc "Enabled package instances shown at this level. For the root (nil), see `FolderGrant.at_root/2`."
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
  @spec templates_at(term(), String.t() | nil, non_neg_integer()) :: page()
  def templates_at(scope, folder_id, page \\ 0)
  def templates_at(_scope, nil, page), do: empty_page(page)

  def templates_at(scope, folder_id, page) do
    ancestors = folder_id |> FolderTree.ancestor_ids() |> Enum.drop(1)

    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(folder_template == true and status in ^@live_statuses)
    |> Ash.Query.filter(is_nil(folder_id) or folder_id in ^ancestors)
    |> Ash.Query.sort(title: :asc, id: :asc)
    |> paged(page, scope)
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

  A template link's `?folder=` sets `template_at?` to true only when it names
  a visible descendant of the template's own folder. Otherwise the dashboard
  renders in its own folder with `template_at?` set to false.
  Returns `{:ok, {dashboard, context}}`, the dashboard with
  `resolved_folder_variables` loaded and a context `%{folder_id, path,
  template_at?}`, or `{:error, reason}` when a read fails, so a caller never
  runs the dashboard's queries without the folder values they need.
  """
  @spec with_folder_variables(term(), AuthoredDashboard.t(), String.t() | nil) ::
          {:ok, {AuthoredDashboard.t(), map()}} | {:error, term()}
  def with_folder_variables(scope, %AuthoredDashboard{} = dashboard, requested_folder_id) do
    with {:ok, at_folder_id} <- template_folder(scope, dashboard, requested_folder_id),
         folder_id = at_folder_id || dashboard.folder_id,
         {:ok, dashboard} <-
           Ash.load(dashboard, [resolved_folder_variables: %{at_folder_id: folder_id}], scope: scope) do
      path = if folder_id, do: scope |> paths([folder_id]) |> Map.get(folder_id, []), else: []
      {:ok, {dashboard, %{folder_id: folder_id, path: path, template_at?: not is_nil(at_folder_id)}}}
    end
  end

  defp template_folder(scope, dashboard, folder_id) when is_binary(folder_id) and folder_id != "" do
    case fetch_folder(scope, folder_id) do
      {:ok, %Folder{id: id}} ->
        {:ok, if(id != dashboard.folder_id and template_applies?(dashboard, id), do: id)}

      {:error, :not_found} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp template_folder(_scope, _dashboard, _folder_id), do: {:ok, nil}

  @doc """
  Searches folders, authored dashboards and package instances the viewer can
  see, paged, each result carrying its visible folder path.

  `filters` is a list of `{field, value}` constraints that must all hold, each
  a case-insensitive substring match: `:title` (the displayed title; for a
  package instance its name, else its package's name, else its route slug),
  `:description` (also the displayed placeholder when there is none),
  `:slug`,
  `:type` (`folder`, `authored` or `package`), `:status`, or `:text` (any of
  those). A kind that has no such field matches nothing for that constraint.
  """
  @spec search(term(), [{atom(), String.t()}], non_neg_integer()) :: map()
  def search(scope, filters, page \\ 0) do
    %{folders: folders, authored: authored, packages: packages} =
      parallel(
        folders: fn -> search_folders(scope, filters, page) end,
        authored: fn -> search_authored(scope, filters, page) end,
        packages: fn -> search_packages(scope, filters, page) end
      )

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

  defp search_folders(scope, filters, page) do
    Folder
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(^all_of(filters, &folder_match/2))
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> paged(page, scope)
  end

  defp search_authored(scope, filters, page) do
    AuthoredDashboard
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(status in ^@live_statuses)
    |> Ash.Query.filter(^all_of(filters, &authored_match/2))
    |> Ash.Query.sort(title: :asc, id: :asc)
    |> paged(page, scope)
  end

  defp search_packages(scope, filters, page) do
    DashboardInstance
    |> Ash.Query.for_read(:enabled)
    |> Ash.Query.load(:dashboard_package)
    |> Ash.Query.filter(^all_of(filters, &package_match/2))
    |> Ash.Query.sort(name: :asc, id: :asc)
    |> paged(page, scope)
  end

  defp all_of(filters, match) do
    Enum.reduce(filters, expr(true), fn {field, value}, acc ->
      text = value |> to_string() |> String.trim() |> String.downcase()
      condition = match.(field, {"%" <> escape_like(text) <> "%", text})
      expr(^acc and ^condition)
    end)
  end

  defp folder_match(:title, {pattern, _text}), do: expr(ilike(name, ^pattern))
  defp folder_match(:slug, {pattern, _text}), do: expr(ilike(slug, ^pattern))
  defp folder_match(:type, {_pattern, text}), do: literal("folder", text)

  defp folder_match(:text, {pattern, text}) do
    expr(ilike(name, ^pattern) or ilike(slug, ^pattern) or ^literal("folder", text))
  end

  defp folder_match(_field, _value), do: expr(false)

  defp authored_match(:title, {pattern, _text}), do: expr(ilike(title, ^pattern))

  defp authored_match(:description, {pattern, text}) do
    expr(ilike(description, ^pattern) or (is_nil(description) and ^literal("srql dashboard", text)))
  end

  defp authored_match(:slug, {pattern, _text}), do: expr(ilike(slug, ^pattern))
  defp authored_match(:type, {_pattern, text}), do: literal("authored", text)

  defp authored_match(:status, {_pattern, text}) do
    statuses = Enum.filter(@live_statuses, &String.contains?(Atom.to_string(&1), text))
    expr(status in ^statuses)
  end

  defp authored_match(:text, {pattern, text} = value) do
    expr(
      ilike(title, ^pattern) or ^authored_match(:description, value) or ilike(slug, ^pattern) or
        ^authored_match(:status, value) or ^literal("authored", text)
    )
  end

  defp authored_match(_field, _value), do: expr(false)

  defp package_match(:title, {pattern, _text}) do
    expr(
      ilike(name, ^pattern) or
        (is_nil(name) and
           (ilike(dashboard_package.name, ^pattern) or
              ((is_nil(dashboard_package.name) or dashboard_package.name == "") and ilike(route_slug, ^pattern))))
    )
  end

  defp package_match(:description, {pattern, text}) do
    expr(
      ilike(dashboard_package.description, ^pattern) or
        ((is_nil(dashboard_package.description) or dashboard_package.description == "") and
           ^literal("signed dashboard package", text))
    )
  end

  defp package_match(:slug, {pattern, _text}), do: expr(ilike(route_slug, ^pattern))
  defp package_match(:type, {_pattern, text}), do: literal("package", text)
  defp package_match(:status, {_pattern, text}), do: literal("active", text)

  defp package_match(:text, {pattern, text} = value) do
    expr(
      ilike(name, ^pattern) or ilike(route_slug, ^pattern) or ilike(dashboard_package.name, ^pattern) or
        ^package_match(:description, value) or ^literal("active", text) or ^literal("package", text)
    )
  end

  defp package_match(_field, _value), do: expr(false)

  defp literal(word, text), do: expr(^String.contains?(word, text))

  @doc """
  Folders matching `text` for a destination picker, with their paths, paged.

  Options: `:page`; `:within`, a folder whose subtree (itself included) bounds
  the choices; `:outside`, a folder whose subtree (itself included) is left
  out. Both apply before paging, so every match is reachable.
  """
  @spec folder_choices(term(), String.t(), keyword()) :: page()
  def folder_choices(scope, text, opts) do
    pattern = "%" <> escape_like(String.trim(text || "")) <> "%"

    result =
      Folder
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(ilike(name, ^pattern))
      |> within_subtree(Keyword.get(opts, :within))
      |> outside_subtree(Keyword.get(opts, :outside))
      |> Ash.Query.sort(name: :asc, id: :asc)
      |> paged(Keyword.get(opts, :page, 0), scope, @choice_page_size)

    paths = paths(scope, Enum.map(result.entries, & &1.id))
    %{result | entries: Enum.map(result.entries, &%{id: &1.id, name: &1.name, path: Map.get(paths, &1.id, [])})}
  end

  defp within_subtree(query, nil), do: query
  defp within_subtree(query, folder_id), do: Ash.Query.filter(query, ^in_subtree(folder_id))

  defp outside_subtree(query, nil), do: query
  defp outside_subtree(query, folder_id), do: Ash.Query.filter(query, not (^in_subtree(folder_id)))

  defp in_subtree(folder_id) do
    expr(
      fragment(
        "? IN (WITH RECURSIVE sub(id) AS (SELECT ? UNION ALL SELECT f.id FROM platform.dashboard_folders f JOIN sub ON f.parent_id = sub.id) SELECT id FROM sub)",
        id,
        type(^folder_id, :uuid)
      )
    )
  end

  @doc """
  Ids among `records` (all of one kind) the viewer may edit, and so move or
  reorder: the global permission, ownership, or an edit grant of their own or
  inherited from a folder, as the resource update policies decide.
  """
  @spec editable_ids(term(), :folder | :authored | :package, [struct()]) :: MapSet.t()
  def editable_ids(_scope, _kind, []), do: MapSet.new()

  def editable_ids(scope, kind, records) do
    ids = Enum.map(records, & &1.id)

    case {Enum.any?(edit_permissions(kind), &holds?(scope, &1)), actor_id(scope)} do
      {true, _actor_id} ->
        MapSet.new(ids)

      {false, nil} ->
        MapSet.new()

      {false, actor_id} ->
        kind
        |> edit_query(actor_id)
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id])
        |> read(scope)
        |> MapSet.new(& &1.id)
    end
  end

  defp edit_permissions(:folder), do: ["analytics.dashboards.edit"]
  defp edit_permissions(:authored), do: ["analytics.dashboards.edit"]
  defp edit_permissions(:package), do: ["dashboards.packages.share", "dashboards.packages.enable"]

  defp edit_query(:folder, actor_id) do
    Folder |> Ash.Query.for_read(:read) |> Ash.Query.filter(^FolderGrant.folder_editable(actor_id))
  end

  defp edit_query(:authored, actor_id) do
    AuthoredDashboard |> Ash.Query.for_read(:read) |> Ash.Query.filter(^SubjectGrant.authored_edit(actor_id))
  end

  defp edit_query(:package, actor_id) do
    DashboardInstance |> Ash.Query.for_read(:read) |> Ash.Query.filter(^SubjectGrant.instance_edit(actor_id))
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

  @doc """
  One page of `query` read with the viewer's scope: at most `size` entries and
  whether more follow. A read the viewer may not make is an empty page; any
  other failed read raises.
  """
  @spec paged(Ash.Query.t(), integer(), term(), pos_integer()) :: page()
  def paged(query, page, scope, size \\ @page_size) do
    page = max(page, 0)

    entries =
      query
      |> Ash.Query.offset(page * size)
      |> Ash.Query.limit(size + 1)
      |> read(scope)

    %{entries: Enum.take(entries, size), page: page, more?: length(entries) > size}
  end

  @doc false
  @spec parallel([{atom(), (-> term())}]) :: map()
  def parallel([]), do: %{}
  def parallel([{key, fun}]), do: %{key => fun.()}

  def parallel(tasks) when is_list(tasks) do
    tasks
    |> Enum.map(fn {key, fun} -> {key, async_safe(fun)} end)
    |> await_named()
  end

  @doc false
  @spec async_safe((-> term())) :: Task.t()
  def async_safe(fun) when is_function(fun, 0) do
    Task.async(fn ->
      try do
        {:ok, fun.()}
      catch
        kind, reason -> {:error, kind, reason, __STACKTRACE__}
      end
    end)
  end

  @doc false
  @spec await_named([{atom(), Task.t()}]) :: map()
  def await_named(named_tasks) when is_list(named_tasks) do
    results =
      named_tasks
      |> Enum.map(fn {_key, task} -> task end)
      |> Task.await_many(:infinity)

    named_tasks
    |> Enum.zip(results)
    |> Map.new(fn {{key, _task}, outcome} -> {key, unwrap_outcome!(outcome)} end)
  end

  @doc false
  @spec unwrap_outcome!(term()) :: term()
  def unwrap_outcome!({:ok, value}), do: value
  def unwrap_outcome!({:error, kind, reason, stacktrace}), do: :erlang.raise(kind, reason, stacktrace)

  @doc false
  @spec shutdown_tasks([Task.t()]) :: :ok
  def shutdown_tasks(tasks) do
    Enum.each(tasks, &Task.shutdown(&1, 5_000))
    :ok
  end

  defp maybe_add_task(tasks, key, true, fun), do: [{key, fun} | tasks]
  defp maybe_add_task(tasks, _key, false, _fun), do: tasks

  defp empty_page(page), do: %{entries: [], page: max(page, 0), more?: false}

  defp read(query, scope) do
    case Ash.read(query, scope: scope) do
      {:ok, records} -> records
      {:error, %Forbidden{}} -> []
      {:error, error} -> raise error
    end
  end

  defp actor_id(%{user: %{id: id}}) when not is_nil(id), do: to_string(id)
  defp actor_id(_scope), do: nil

  defp escape_like(text) do
    String.replace(text, ~r/[\\%_]/, fn char -> "\\" <> char end)
  end
end
