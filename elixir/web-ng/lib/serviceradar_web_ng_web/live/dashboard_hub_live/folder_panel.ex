defmodule ServiceRadarWebNGWeb.DashboardHubLive.FolderPanel do
  @moduledoc """
  Folder management for the dashboard hub: new folder, edit (name, visibility,
  inherited variables), access grants, delete, subtree export and import.

  Acts on the folder being viewed (`folder` nil: the root, where only new
  folder and import apply). Writes go through
  `ServiceRadarWebNG.Dashboards.Catalog.Folders` and `Catalog.Transfer` with the
  viewer's scope; the resource policies refuse what the viewer may not do. A
  completed change is reported to the hub with `{:catalog_changed, flash, to}`.
  """
  use ServiceRadarWebNGWeb, :live_component

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders
  alias ServiceRadarWebNG.Dashboards.Catalog.Transfer
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.AccessControls

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:tab, nil)
     |> assign(:grants, %{entries: [], page: 0, more?: false})
     |> assign(:principals, %{users: [], groups: []})
     |> assign(:error, nil)
     |> allow_upload(:catalog, accept: ~w(.json), max_entries: 1, max_file_size: Transfer.max_bytes())}
  end

  @impl true
  def update(assigns, socket) do
    {:ok, assign(socket, assigns)}
  end

  @impl true
  def handle_event("tab", %{"tab" => tab}, socket) do
    tab = if socket.assigns.tab == tab, do: nil, else: tab
    socket = assign(socket, tab: tab, error: nil)
    {:noreply, if(tab == "access", do: load_access(socket, 0), else: socket)}
  end

  def handle_event("create_folder", %{"folder" => params}, socket) do
    parent_id = folder_id(socket)

    case Folders.create(socket.assigns.scope, parent_id, Map.take(params, ["name", "visibility"])) do
      {:ok, folder} -> changed(socket, "Folder #{folder.name} created", ~p"/dashboards?#{%{folder: folder.id}}")
      {:error, reason} -> {:noreply, assign(socket, :error, format_error(reason))}
    end
  end

  def handle_event("update_folder", %{"folder" => params}, socket) do
    with {:ok, variables} <- Folders.parse_variables(params["variables"] || ""),
         attrs = params |> Map.take(["name", "visibility"]) |> Map.put("variables", variables),
         {:ok, _folder} <- Folders.update(socket.assigns.scope, socket.assigns.folder, attrs) do
      changed(socket, "Folder updated", nil)
    else
      {:error, reason} -> {:noreply, assign(socket, :error, format_error(reason))}
    end
  end

  def handle_event("delete_folder", _params, socket) do
    folder = socket.assigns.folder
    to = if folder.parent_id, do: ~p"/dashboards?#{%{folder: folder.parent_id}}", else: ~p"/dashboards"

    case Folders.delete(socket.assigns.scope, folder) do
      :ok -> changed(socket, "Folder #{folder.name} deleted", to)
      {:error, reason} -> {:noreply, assign(socket, :error, format_error(reason))}
    end
  end

  def handle_event("grant", %{"grant" => params}, socket) do
    with {:ok, subject_type, subject_id} <- grant_subject(params),
         {:ok, access} <- grant_access(params["access"]),
         {:ok, _grant} <- Folders.grant(socket.assigns.scope, folder_id(socket), subject_type, subject_id, access) do
      {:noreply, socket |> assign(:error, nil) |> load_access(socket.assigns.grants.page)}
    else
      {:error, reason} -> {:noreply, assign(socket, :error, format_error(reason))}
    end
  end

  def handle_event("revoke", %{"id" => grant_id}, socket) do
    case Folders.revoke(socket.assigns.scope, grant_id) do
      :ok -> {:noreply, socket |> assign(:error, nil) |> load_access(socket.assigns.grants.page)}
      {:error, reason} -> {:noreply, assign(socket, :error, format_error(reason))}
    end
  end

  def handle_event("grants_page", %{"page" => page}, socket) do
    {:noreply, load_access(socket, max(String.to_integer(page), 0))}
  end

  def handle_event("upload_change", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket) do
    {:noreply, cancel_upload(socket, :catalog, ref)}
  end

  def handle_event("import", _params, socket) do
    scope = socket.assigns.scope

    case consume_catalog_upload(socket) do
      [body] ->
        case Transfer.import(scope, folder_id(socket), body) do
          {:ok, counts} -> changed(socket, import_summary(counts), nil)
          {:error, reason} -> {:noreply, assign(socket, :error, reason)}
        end

      _ ->
        {:noreply, assign(socket, :error, "Choose a catalog document to import")}
    end
  end

  # Sobelow cannot see where `path` comes from: consume_uploaded_entries/3 hands
  # back a temp file Phoenix created and named. The CONTENT is untrusted and is
  # validated by Transfer.import/3 before anything is written.
  @sobelow_skip ["Traversal.FileModule"]
  defp consume_catalog_upload(socket) do
    consume_uploaded_entries(socket, :catalog, fn %{path: path}, _entry -> {:ok, File.read!(path)} end)
  end

  defp changed(socket, message, to) do
    send(self(), {:catalog_changed, message, to})
    {:noreply, assign(socket, tab: nil, error: nil)}
  end

  defp load_access(socket, page) do
    scope = socket.assigns.scope

    users =
      if RBAC.can?(scope, "analytics.share_principals.view"), do: Dashboards.list_share_principals(scope), else: []

    groups = if RBAC.can?(scope, "identity.user_groups.view"), do: Dashboards.list_user_groups(scope), else: []

    socket =
      case Folders.list_grants(scope, folder_id(socket), page) do
        {:ok, grants} ->
          assign(socket, :grants, grants)

        {:error, reason} ->
          assign(socket,
            grants: %{entries: [], page: 0, more?: false},
            error: "Could not load grants: #{format_error(reason)}"
          )
      end

    assign(socket, :principals, %{users: users, groups: groups})
  end

  defp grant_subject(%{"subject" => "user:" <> id}), do: {:ok, :user, id}
  defp grant_subject(%{"subject" => "group:" <> id}), do: {:ok, :group, id}
  defp grant_subject(_params), do: {:error, "Choose a user or group"}

  defp grant_access("edit"), do: {:ok, :edit}
  defp grant_access(_access), do: {:ok, :view}

  defp folder_id(%{assigns: %{folder: %{id: id}}}), do: id
  defp folder_id(_socket), do: nil

  defp import_summary(counts) do
    "Imported: #{counts.folders_created} folders and #{counts.dashboards_created} dashboards created, " <>
      "#{counts.folders_kept} folders and #{counts.dashboards_kept} dashboards already present"
  end

  defp format_error(%Ash.Error.Forbidden{}), do: "Not authorized"
  defp format_error(%{__exception__: true} = error), do: Exception.message(error)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  defp subject_options(%{users: users, groups: groups}) do
    Enum.map(groups, &{"Group: #{&1.name}", "group:#{&1.id}"}) ++
      Enum.map(users, &{"User: #{&1.email}", "user:#{&1.id}"})
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="rounded-sr-surface border border-sr-line bg-sr-surface p-3">
      <div class="flex flex-wrap items-center gap-2">
        <.ui_button
          :if={@can_create?}
          type="button"
          size="xs"
          variant="ghost"
          phx-click="tab"
          phx-value-tab="new"
          phx-target={@myself}
        >
          <.icon name="hero-folder-plus" class="size-4" /> New folder
        </.ui_button>
        <.ui_button
          :if={@folder}
          type="button"
          size="xs"
          variant="ghost"
          phx-click="tab"
          phx-value-tab="edit"
          phx-target={@myself}
        >
          <.icon name="hero-pencil-square" class="size-4" /> Edit folder
        </.ui_button>
        <.ui_button
          :if={@folder && @can_share?}
          type="button"
          size="xs"
          variant="ghost"
          phx-click="tab"
          phx-value-tab="access"
          phx-target={@myself}
        >
          <.icon name="hero-user-group" class="size-4" /> Access
        </.ui_button>
        <.ui_button
          :if={@can_create?}
          type="button"
          size="xs"
          variant="ghost"
          phx-click="tab"
          phx-value-tab="import"
          phx-target={@myself}
        >
          <.icon name="hero-arrow-down-tray" class="size-4" /> Import
        </.ui_button>
        <.ui_button
          :if={@folder}
          href={~p"/dashboards/folders/#{@folder.id}/export.json"}
          size="xs"
          variant="ghost"
        >
          <.icon name="hero-arrow-up-tray" class="size-4" /> Export
        </.ui_button>
      </div>

      <p :if={@error} class="mt-3 text-sm text-red-600 dark:text-red-300">{@error}</p>

      <.form
        :if={@tab == "new"}
        for={%{}}
        as={:folder}
        id="catalog-new-folder"
        phx-submit="create_folder"
        phx-target={@myself}
        class="mt-3 flex flex-wrap items-end gap-2"
      >
        <.input name="folder[name]" value="" label="Name" required />
        <.input
          name="folder[visibility]"
          type="select"
          value="shared"
          label="Visibility"
          options={visibility_options()}
        />
        <.ui_button type="submit" size="sm" variant="primary">Create</.ui_button>
      </.form>

      <.form
        :if={@tab == "edit" && @folder}
        for={%{}}
        as={:folder}
        id="catalog-edit-folder"
        phx-submit="update_folder"
        phx-target={@myself}
        class="mt-3 grid gap-3 lg:grid-cols-2"
      >
        <.input name="folder[name]" value={@folder.name} label="Name" required />
        <.input
          name="folder[visibility]"
          type="select"
          value={to_string(@folder.visibility)}
          label="Visibility"
          options={visibility_options()}
        />
        <.input
          name="folder[variables]"
          type="textarea"
          value={Folders.format_variables(@folder.variables)}
          label="Variables (name=value per line, inherited below)"
        />
        <div class="flex items-end gap-2">
          <.ui_button type="submit" size="sm" variant="primary">Save</.ui_button>
          <.ui_button
            type="button"
            size="sm"
            variant="ghost"
            phx-click="delete_folder"
            phx-target={@myself}
            data-confirm="Delete this empty folder?"
          >
            <.icon name="hero-trash" class="size-4" /> Delete
          </.ui_button>
        </div>
      </.form>

      <div :if={@tab == "access" && @folder} id="catalog-folder-access" class="mt-3 space-y-3">
        <p class="text-xs text-sr-muted">
          Grants here reach shared dashboards in this folder and its subfolders.
          Any private folder, including this one, stops these grants. Private dashboards stay private.
        </p>
        <div :for={grant <- @grants.entries} class="flex items-center justify-between gap-2 text-sm">
          <span>{AccessControls.grant_label(grant)}
          <.ui_badge size="sm" variant="outline">{grant.access}</.ui_badge></span>
          <.ui_button
            type="button"
            size="xs"
            variant="ghost"
            phx-click="revoke"
            phx-value-id={grant.id}
            phx-target={@myself}
          >Revoke</.ui_button>
        </div>
        <div :if={@grants.page > 0 or @grants.more?} class="flex items-center gap-2 text-xs">
          <.ui_button
            :if={@grants.page > 0}
            type="button"
            size="xs"
            variant="ghost"
            phx-click="grants_page"
            phx-value-page={@grants.page - 1}
            phx-target={@myself}
          >Previous</.ui_button>
          <span class="text-sr-muted">Page {@grants.page + 1}</span>
          <.ui_button
            :if={@grants.more?}
            type="button"
            size="xs"
            variant="ghost"
            phx-click="grants_page"
            phx-value-page={@grants.page + 1}
            phx-target={@myself}
          >Next</.ui_button>
        </div>
        <.form
          for={%{}}
          as={:grant}
          phx-submit="grant"
          phx-target={@myself}
          class="flex flex-wrap items-end gap-2"
        >
          <.input
            name="grant[subject]"
            type="select"
            value=""
            label="User or group"
            prompt="Choose..."
            options={subject_options(@principals)}
          />
          <.input
            name="grant[access]"
            type="select"
            value="view"
            label="Access"
            options={AccessControls.access_select_options()}
          />
          <.ui_button type="submit" size="sm" variant="neutral">Grant</.ui_button>
        </.form>
      </div>

      <.form
        :if={@tab == "import"}
        for={%{}}
        as={:upload}
        id="catalog-import"
        phx-change="upload_change"
        phx-submit="import"
        phx-target={@myself}
        class="mt-3 flex flex-wrap items-end gap-2"
      >
        <.live_file_input upload={@uploads.catalog} class={ui_field_class(size: "sm")} />
        <.ui_button type="submit" size="sm" variant="primary">Import here</.ui_button>
        <div
          :for={entry <- @uploads.catalog.entries}
          class="flex w-full flex-wrap items-center gap-3 text-xs"
        >
          <span class="truncate text-sr-muted">{entry.client_name}</span>
          <button
            type="button"
            phx-click="cancel_upload"
            phx-value-ref={entry.ref}
            phx-target={@myself}
            class="text-sr-muted hover:text-sr-ink"
          >
            Remove
          </button>
          <span :for={error <- upload_errors(@uploads.catalog, entry)} class="text-sr-error">
            {upload_error_message(error)}
          </span>
        </div>
        <p :for={error <- upload_errors(@uploads.catalog)} class="w-full text-xs text-sr-error">
          {upload_error_message(error)}
        </p>
        <p class="w-full text-xs text-sr-muted">
          Creates folders and dashboards that do not exist yet; existing ones are kept as they are.
        </p>
      </.form>
    </section>
    """
  end

  defp upload_error_message(:too_large), do: "File is larger than #{Transfer.max_bytes_label()}"
  defp upload_error_message(:not_accepted), do: "Only .json catalog documents are accepted"
  defp upload_error_message(:too_many_files), do: "Upload one file at a time"
  defp upload_error_message(error), do: "Upload failed: #{inspect(error)}"

  defp visibility_options,
    do: [{"Shared (grant holders)", "shared"}, {"Public (everyone)", "public"}, {"Private (only me)", "private"}]
end
