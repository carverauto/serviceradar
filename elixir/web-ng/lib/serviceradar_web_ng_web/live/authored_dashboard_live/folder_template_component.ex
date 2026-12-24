defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.FolderTemplateComponent do
  @moduledoc """
  Marks an authored dashboard as a folder template, after previewing it.

  A template is offered at every folder below its own and renders there with
  that folder's variables (dashboard-catalog spec, "Folder templates render per
  folder"). Because one bad query then misfires in every folder, the editor
  must first pick a folder and see what each panel's queries (its own and any
  trend query) resolve to there, with the row count each returns; only then is
  "Make folder template" offered. Changing the panels, variables or folder
  discards the preview.
  Turning a template back into an ordinary dashboard needs no preview.
  """
  use ServiceRadarWebNGWeb, :live_component

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.DashboardVariables
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData

  @impl true
  def mount(socket), do: {:ok, assign(socket, query: "", choices: [], page: 0, more?: false, preview: nil, error: nil)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    preview = socket.assigns.preview

    if preview && preview.fingerprint != fingerprint(socket.assigns.dashboard),
      do: {:ok, assign(socket, :preview, nil)},
      else: {:ok, socket}
  end

  @impl true
  def handle_event("search", %{"q" => query}, socket) do
    if String.trim(query) == "" do
      {:noreply, assign(socket, query: query, choices: [], page: 0, more?: false)}
    else
      case choices(socket, query, 0) do
        {:ok, result} ->
          {:noreply, assign(socket, query: query, choices: result.entries, page: 0, more?: result.more?, error: nil)}

        {:error, message} ->
          {:noreply, assign(socket, query: query, choices: [], page: 0, more?: false, error: message)}
      end
    end
  end

  def handle_event("page", %{"page" => page}, socket) do
    page = max(String.to_integer(page), 0)

    case choices(socket, socket.assigns.query, page) do
      {:ok, result} ->
        {:noreply, assign(socket, choices: result.entries, page: page, more?: result.more?, error: nil)}

      {:error, message} ->
        {:noreply, assign(socket, :error, message)}
    end
  end

  def handle_event("preview", %{"folder" => folder_id}, socket) do
    scope = socket.assigns.scope
    dashboard = %{socket.assigns.dashboard | folder_template: true}

    case Catalog.with_folder_variables(scope, dashboard, folder_id) do
      {:ok, {resolved, context}} ->
        if context.template_at? or context.folder_id == folder_id do
          {:noreply, assign(socket, preview: preview(scope, socket.assigns.dashboard, resolved, context), error: nil)}
        else
          {:noreply, assign(socket, :error, "That folder is not below this dashboard's folder")}
        end

      {:error, reason} ->
        {:noreply, assign(socket, preview: nil, error: "Could not resolve the folder: #{format_error(reason)}")}
    end
  end

  # Not `value`: the browser overwrites that key with the button's own (empty) value.
  def handle_event("set_template", %{"enabled" => value}, socket) do
    template? = value == "true"

    if template? and is_nil(socket.assigns.preview) do
      {:noreply, assign(socket, :error, "Preview the template at a folder first")}
    else
      case Dashboards.update_authored_dashboard(socket.assigns.scope, socket.assigns.dashboard, %{
             folder_template: template?
           }) do
        {:ok, updated} ->
          send(self(), {:folder_template_changed, updated})
          {:noreply, assign(socket, preview: nil, error: nil)}

        {:error, reason} ->
          {:noreply, assign(socket, :error, format_error(reason))}
      end
    end
  end

  defp preview(scope, dashboard, resolved, context) do
    variables = DashboardVariables.list(resolved)
    values = DashboardVariables.values(variables, %{})

    panels =
      dashboard
      |> RuntimeData.panels()
      |> Enum.flat_map(&panel_previews(scope, &1, values, variables))

    %{path: context.path, values: values, panels: panels, fingerprint: fingerprint(dashboard)}
  end

  defp choices(socket, query, page) do
    {:ok, Catalog.folder_choices(socket.assigns.scope, query, page: page, within: socket.assigns.dashboard.folder_id)}
  rescue
    error -> {:error, "Could not load folders: #{Exception.message(error)}"}
  end

  defp panel_previews(scope, panel, values, variables) do
    own =
      query_preview(
        panel.title,
        panel.srql_query,
        values,
        variables,
        RuntimeData.preview_panel_query(scope, panel, values, variables)
      )

    case RuntimeData.preview_trend_query(scope, panel, values, variables) do
      nil ->
        [own]

      result ->
        trend_query = Map.get(panel.visual_config || %{}, "trend_query")
        [own, query_preview("#{panel.title} (trend)", trend_query, values, variables, result)]
    end
  end

  defp query_preview(title, query, values, variables, result) do
    shown =
      case result do
        {:ok, %{query: executed}} when is_binary(executed) -> executed
        _ -> DashboardVariables.substitute(query, values, variables)
      end

    %{title: title, query: shown, result: summarize(result)}
  end

  defp fingerprint(dashboard) do
    panels =
      dashboard
      |> RuntimeData.panels()
      |> Enum.map(&{&1.id, &1.srql_query, &1.visual_type, &1.data_binding, &1.visual_config})

    :erlang.phash2({dashboard.folder_id, dashboard.variables, panels})
  end

  defp summarize({:ok, %{row_count: count}}) when is_integer(count), do: "#{count} rows"
  defp summarize({:ok, _result}), do: "ok"
  defp summarize({:error, reason}), do: "error: #{format_error(reason)}"
  defp summarize(_other), do: "no result"

  defp format_error(%Ash.Error.Forbidden{}), do: "Not authorized"
  defp format_error(%{__exception__: true} = error), do: Exception.message(error)
  defp format_error(reason) when is_binary(reason), do: reason
  defp format_error(reason), do: inspect(reason)

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="rounded-lg border border-sr-line bg-sr-canvas p-4">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 class="text-sm font-semibold">Folder template</h3>
          <p class="text-xs text-sr-muted">
            A template is offered in every folder below its own and uses that folder's variables.
          </p>
        </div>
        <.ui_button
          :if={@dashboard.folder_template}
          type="button"
          size="xs"
          variant="neutral"
          phx-click="set_template"
          phx-value-enabled="false"
          phx-target={@myself}
        >
          Stop being a template
        </.ui_button>
      </div>

      <p :if={@error} class="mt-2 text-sm text-red-600 dark:text-red-400">{@error}</p>

      <form phx-change="search" phx-submit="search" phx-target={@myself} class="mt-3">
        <input
          type="search"
          name="q"
          value={@query}
          phx-debounce="250"
          placeholder="Preview at folder..."
          class={ui_field_class(size: "sm", class: "w-full")}
        />
      </form>
      <ul class="mt-2 space-y-1 text-sm">
        <li :for={choice <- @choices} class="flex items-center justify-between gap-2">
          <span class="truncate">{Enum.map_join(choice.path, " / ", & &1.name)}</span>
          <.ui_button
            type="button"
            size="xs"
            variant="ghost"
            phx-click="preview"
            phx-value-folder={choice.id}
            phx-target={@myself}
          >
            Preview
          </.ui_button>
        </li>
      </ul>
      <div :if={@page > 0 or @more?} class="mt-2 flex items-center gap-2 text-xs">
        <.ui_button
          :if={@page > 0}
          type="button"
          size="xs"
          variant="ghost"
          phx-click="page"
          phx-value-page={@page - 1}
          phx-target={@myself}
        >
          Previous
        </.ui_button>
        <span class="text-sr-muted">Page {@page + 1}</span>
        <.ui_button
          :if={@more?}
          type="button"
          size="xs"
          variant="ghost"
          phx-click="page"
          phx-value-page={@page + 1}
          phx-target={@myself}
        >
          Next
        </.ui_button>
      </div>

      <div :if={@preview} id="folder-template-preview" class="mt-3 space-y-2 text-sm">
        <p class="text-xs text-sr-muted">
          At {Enum.map_join(@preview.path, " / ", & &1.name)} with {Enum.map_join(
            @preview.values,
            ", ",
            fn {name, value} -> "#{name}=#{value}" end
          )}
        </p>
        <div :for={panel <- @preview.panels} class="rounded border border-sr-line p-2">
          <div class="flex justify-between gap-2">
            <span class="font-medium">{panel.title}</span>
            <span class="text-xs text-sr-muted">{panel.result}</span>
          </div>
          <code class="mt-1 block break-all text-xs text-sr-muted">{panel.query}</code>
        </div>
        <.ui_button
          :if={!@dashboard.folder_template}
          type="button"
          size="xs"
          variant="primary"
          phx-click="set_template"
          phx-value-enabled="true"
          phx-target={@myself}
        >
          Make folder template
        </.ui_button>
      </div>
    </section>
    """
  end
end
