defmodule ServiceRadarWebNGWeb.DashboardHubLive.Index do
  @moduledoc """
  The dashboard hub: the dashboard catalog one folder at a time
  (`?folder=<id>`, root when absent), or search results across the whole
  catalog (the top-bar SRQL `?q=`), paged with `?page=`.

  Nothing is read in the disconnected mount; each request loads one level or
  one search page asynchronously (`Items.load/2`).
  """
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.DashboardHubLive.Components

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DashboardHubLive.FolderPanel
  alias ServiceRadarWebNGWeb.DashboardHubLive.Items
  alias ServiceRadarWebNGWeb.DashboardHubLive.MoveDialog
  alias ServiceRadarWebNGWeb.DashboardHubLive.Srql

  @current_path "/dashboards"

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns.current_scope

    {:ok,
     socket
     |> assign(:page_title, "Dashboards")
     |> assign(:current_path, @current_path)
     |> assign(:loading?, connected?(socket))
     |> assign(:request, %{folder_id: nil, q: nil, filters: [], page: 0})
     |> assign(:view, nil)
     |> assign(:moving, nil)
     |> assign(:system_default_slug, Items.system_default_slug())
     |> assign(:can_import_reports?, can_import_reports?(scope))
     |> assign(:can_create?, RBAC.can?(scope, "analytics.dashboards.create"))
     |> assign(:can_share?, RBAC.can?(scope, "analytics.dashboards.share"))
     |> Srql.assign_srql(Srql.default_query())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    query = Srql.normalize(params["q"])
    filters = Items.search_filters(query)

    request = %{
      folder_id: blank_to_nil(params["folder"]),
      q: if(filters != [], do: query),
      filters: filters,
      page: parse_page(params["page"])
    }

    socket =
      socket
      |> assign(:view, if(request == socket.assigns.request, do: socket.assigns.view))
      |> assign(:request, request)
      |> assign(:moving, nil)
      |> Srql.assign_srql(query)

    {:noreply, if(connected?(socket), do: load(socket), else: socket)}
  end

  @impl true
  def handle_async(:load, {:ok, {request, _result}}, %{assigns: %{request: current}} = socket)
      when request != current,
      do: {:noreply, socket}

  def handle_async(:load, {:ok, {_request, {:ok, view}}}, socket) do
    {:noreply, socket |> assign(:view, view) |> assign(:loading?, false)}
  end

  def handle_async(:load, {:ok, {_request, {:error, :not_found}}}, socket) do
    {:noreply,
     socket
     |> assign(:loading?, false)
     |> put_flash(:error, "Folder not found")
     |> push_patch(to: ~p"/dashboards")}
  end

  def handle_async(:load, {:ok, {_request, {:error, reason}}}, socket) do
    {:noreply,
     socket
     |> assign(:view, nil)
     |> assign(:loading?, false)
     |> put_flash(:error, "Could not load dashboards: #{load_error(reason)}")}
  end

  def handle_async(:load, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:view, nil)
     |> assign(:loading?, false)
     |> put_flash(:error, "Could not load dashboards: #{load_error(reason)}")}
  end

  defp load_error({%{__exception__: true} = error, _stacktrace}), do: Exception.message(error)
  defp load_error(%{__exception__: true} = error), do: Exception.message(error)
  defp load_error(reason), do: inspect(reason)

  @impl true
  def handle_info({:catalog_changed, message, nil}, socket) do
    {:noreply, socket |> assign(:moving, nil) |> put_flash(:info, message) |> load()}
  end

  def handle_info({:catalog_changed, message, to}, socket) do
    {:noreply, socket |> put_flash(:info, message) |> push_patch(to: to)}
  end

  def handle_info(:close_move, socket), do: {:noreply, assign(socket, :moving, nil)}

  @impl true
  def handle_event("toggle_favorite", %{"type" => type, "id" => id, "favorite" => favorite}, socket) do
    with {:ok, target_type} <- target_type(type),
         {:ok, _preference} <-
           Dashboards.set_dashboard_favorite(socket.assigns.current_scope, target_type, id, favorite != "true") do
      {:noreply, load(socket)}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, "Favorite update failed: #{format_error(reason)}")}
    end
  end

  def handle_event("set_default", %{"type" => type, "id" => id}, socket) do
    scope = socket.assigns.current_scope

    with {:ok, target_type} <- target_type(type),
         {:ok, user} <- Dashboards.set_default_dashboard(scope, target_type, id) do
      {:noreply,
       socket
       |> assign(:current_scope, %{scope | user: user})
       |> put_flash(:info, "Default dashboard set. You'll land on it after signing in.")
       |> load()}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, "Default update failed: #{format_error(reason)}")}
    end
  end

  def handle_event("open_move", %{"type" => type, "id" => id, "title" => title}, socket)
      when type in ["folder", "authored", "package"] do
    {:noreply, assign(socket, :moving, %{type: type, id: id, title: title})}
  end

  def handle_event("reorder_folder", %{"id" => id, "direction" => direction}, socket)
      when direction in ["up", "down"] do
    case Folders.reorder(socket.assigns.current_scope, id, String.to_existing_atom(direction)) do
      :ok -> {:noreply, load(socket)}
      {:error, reason} -> {:noreply, put_flash(socket, :error, "Reorder failed: #{format_error(reason)}")}
    end
  end

  def handle_event("srql_" <> _ = event, params, socket), do: Srql.handle_event(event, params, socket)

  defp load(socket) do
    scope = socket.assigns.current_scope
    request = socket.assigns.request

    socket
    |> assign(:loading?, true)
    |> start_async(:load, fn -> {request, Items.load(scope, request)} end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      page_title={@page_title}
      shell={:operations}
      srql={@srql}
    >
      <div class="mx-auto flex w-full max-w-7xl flex-col gap-6 px-4 py-6 sm:px-6 lg:px-8">
        <section class="flex flex-col gap-3 border-b border-sr-line pb-5 lg:flex-row lg:items-end lg:justify-between">
          <div>
            <p class="text-sm font-medium text-sr-brand">Dashboards</p>
            <h1 class="mt-1 text-2xl font-semibold tracking-tight text-sr-ink">
              Dashboard &amp; Report Library
            </h1>
            <p class="mt-2 max-w-3xl text-sm text-sr-muted">
              Browse the dashboard catalog by folder, or search every dashboard, package and folder you can see.
            </p>
          </div>
          <div class="flex flex-wrap gap-2">
            <.ui_button
              :if={@view && @view[:default_item]}
              navigate={@view.default_item.href}
              size="sm"
              variant="primary"
            >
              <.icon name="hero-play" class="size-4" /> Open default
            </.ui_button>
            <.ui_button navigate={~p"/analytics"} size="sm" variant="ghost">
              <.icon name="hero-plus" class="size-4" /> Create
            </.ui_button>
            <.ui_button
              :if={@can_import_reports?}
              navigate={~p"/dashboards/reports/import"}
              size="sm"
              variant="ghost"
            >
              <.icon name="hero-arrow-down-tray" class="size-4" /> Import report
            </.ui_button>
          </div>
        </section>

        <div
          :if={@loading? and is_nil(@view)}
          class="rounded-sr-surface border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
        >
          Loading dashboards...
        </div>

        <.level_view
          :if={@view && @view.mode == :level}
          view={@view}
          request={@request}
          moving={@moving}
          current_scope={@current_scope}
          can_create?={@can_create?}
          can_share?={@can_share?}
          system_default_slug={@system_default_slug}
        />

        <.search_view :if={@view && @view.mode == :search} view={@view} request={@request} />
      </div>
    </Layouts.app>
    """
  end

  defp level_view(assigns) do
    ~H"""
    <.breadcrumbs crumbs={@view.breadcrumbs} />

    <.live_component
      :if={@can_create? or @view.folder}
      module={FolderPanel}
      id={"folder-panel-#{(@view.folder && @view.folder.id) || "root"}"}
      folder={@view.folder}
      scope={@current_scope}
      can_create?={@can_create?}
      can_share?={@can_share?}
    />

    <.live_component
      :if={@moving}
      module={MoveDialog}
      id={"catalog-move-#{@moving.type}-#{@moving.id}"}
      item={@moving}
      scope={@current_scope}
    />

    <section
      :if={@view[:default_item]}
      class="rounded-sr-surface border border-sr-brand/25 bg-sr-subtle p-4"
    >
      <p class="text-xs font-semibold uppercase tracking-[0.14em] text-sr-brand">Default Dashboard</p>
      <h2 class="mt-1 text-lg font-semibold text-sr-ink">{@view.default_item.title}</h2>
      <p class="mt-1 text-sm text-sr-muted">{@view.default_item.description}</p>
    </section>

    <section
      :if={@view.system_default_missing?}
      class="rounded-sr-surface border border-amber-500/30 bg-amber-500/10 p-4 text-sm text-amber-900 dark:text-amber-200"
    >
      The bundled service availability dashboard package is not enabled at /dashboards/{@system_default_slug}.
    </section>

    <.card_section id="catalog-favorites" title="Favorites" items={@view.favorites} />
    <.folder_list
      :if={@view.folders != []}
      folders={@view.folders}
      reorder?={true}
      can_move?={true}
    />

    <.card_section
      id="catalog-templates"
      title="Folder templates"
      note="Defined in a folder above; they open here with this folder's variables."
      items={@view.templates}
    />
    <.card_section
      id="catalog-reports"
      title="Reports"
      items={Enum.filter(@view.authored, & &1.report?)}
      can_move?={true}
    />
    <.card_section
      id="catalog-dashboards"
      title="Dashboards"
      items={Enum.reject(@view.authored, & &1.report?)}
      can_move?={true}
    />
    <.card_section
      id="catalog-packages"
      title="Dashboard packages"
      items={@view.packages}
      can_move?={true}
    />

    <div
      :if={
        @request.page == 0 and @view.folders == [] and @view.authored == [] and @view.packages == [] and
          @view.templates == [] and @view.favorites == []
      }
      class="rounded-sr-surface border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
    >
      {if @view.folder, do: "This folder is empty.", else: "No dashboards are available yet."}
    </div>

    <.pager page={@request.page} more?={@view.more?} params={page_params(@request)} />
    """
  end

  defp search_view(assigns) do
    ~H"""
    <p class="text-sm text-sr-muted">
      Results for <span class="font-semibold text-sr-ink">{@request.q}</span>
      <.link patch={~p"/dashboards"} class="ml-2 text-sr-brand">Clear</.link>
    </p>
    <.folder_list :if={@view.folders != []} folders={@view.folders} />
    <.card_section id="catalog-search-dashboards" title="Dashboards" items={@view.authored} />
    <.card_section id="catalog-search-packages" title="Dashboard packages" items={@view.packages} />
    <div
      :if={@view.folders == [] and @view.authored == [] and @view.packages == []}
      class="rounded-sr-surface border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
    >
      Nothing matches.
    </div>
    <.pager page={@request.page} more?={@view.more?} params={page_params(@request)} />
    """
  end

  defp page_params(%{q: q}) when is_binary(q), do: %{q: q}
  defp page_params(%{folder_id: nil}), do: %{}
  defp page_params(%{folder_id: folder_id}), do: %{folder: folder_id}

  defp can_import_reports?(scope) do
    RBAC.can?(scope, "analytics.dashboards.create") and RBAC.can?(scope, "analytics.dashboards.edit")
  end

  defp target_type("authored"), do: {:ok, :authored}
  defp target_type("package"), do: {:ok, :package}
  defp target_type(_type), do: {:error, :invalid_dashboard_type}

  defp format_error(:invalid_dashboard_type), do: "Unknown dashboard type"
  defp format_error(%Ash.Error.Forbidden{}), do: "Not authorized"
  defp format_error(%{__exception__: true} = error), do: Exception.message(error)
  defp format_error(_reason), do: "Unable to update"

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp parse_page(value) when is_binary(value) do
    case Integer.parse(value) do
      {page, ""} when page >= 0 -> page
      _ -> 0
    end
  end

  defp parse_page(_value), do: 0
end
