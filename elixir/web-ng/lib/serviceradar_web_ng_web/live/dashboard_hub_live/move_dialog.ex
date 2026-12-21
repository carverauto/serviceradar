defmodule ServiceRadarWebNGWeb.DashboardHubLive.MoveDialog do
  @moduledoc """
  Files a folder, authored dashboard or package instance into another folder.

  The destination is found by name search (`Catalog.folder_choices/3`, a page
  of matches with their paths, one page at a time) rather than a tree, so the
  picker works the same for ten folders or ten thousand. A folder being moved
  never offers itself or anything below it. Moving never changes a dashboard's
  route.
  """
  use ServiceRadarWebNGWeb, :live_component

  alias ServiceRadarWebNG.Dashboards.Catalog
  alias ServiceRadarWebNG.Dashboards.Catalog.Folders

  @impl true
  def mount(socket), do: {:ok, assign(socket, choices: [], page: 0, more?: false, query: "", error: nil)}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl true
  def handle_event("search", %{"q" => query}, socket) do
    if String.trim(query) == "" do
      {:noreply, assign(socket, choices: [], page: 0, more?: false, query: query)}
    else
      case choices(socket, query, 0) do
        {:ok, result} ->
          {:noreply, assign(socket, choices: result.entries, page: 0, more?: result.more?, query: query, error: nil)}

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

  def handle_event("move", %{"to" => target}, socket) do
    %{type: type, id: id, title: title} = socket.assigns.item
    target_id = if target == "root", do: nil, else: target

    case Folders.move(socket.assigns.scope, kind(type), id, target_id) do
      {:ok, _record} ->
        send(self(), {:catalog_changed, "Moved #{title}", nil})
        {:noreply, socket}

      {:error, reason} ->
        {:noreply, assign(socket, :error, format_error(reason))}
    end
  end

  def handle_event("cancel", _params, socket) do
    send(self(), :close_move)
    {:noreply, socket}
  end

  defp kind("folder"), do: :folder
  defp kind("authored"), do: :authored
  defp kind("package"), do: :package

  defp choices(socket, query, page) do
    {:ok, Catalog.folder_choices(socket.assigns.scope, query, page: page, outside: moving_folder(socket.assigns.item))}
  rescue
    error -> {:error, "Could not load folders: #{Exception.message(error)}"}
  end

  defp moving_folder(%{type: "folder", id: id}), do: id
  defp moving_folder(_item), do: nil

  defp format_error(%Ash.Error.Forbidden{}), do: "Not authorized to move it there"
  defp format_error(%{__exception__: true} = error), do: Exception.message(error)
  defp format_error(reason), do: inspect(reason)

  @impl true
  def render(assigns) do
    ~H"""
    <section id={@id} class="rounded-sr-surface border border-sr-brand/40 bg-sr-surface p-4">
      <div class="flex items-center justify-between gap-2">
        <h2 class="text-sm font-semibold text-sr-ink">Move "{@item.title}"</h2>
        <.ui_button type="button" size="xs" variant="ghost" phx-click="cancel" phx-target={@myself}>
          <.icon name="hero-x-mark" class="size-4" /> Cancel
        </.ui_button>
      </div>
      <p :if={@error} class="mt-2 text-sm text-red-600 dark:text-red-300">{@error}</p>
      <form phx-change="search" phx-submit="search" phx-target={@myself} class="mt-3">
        <input
          type="search"
          name="q"
          value={@query}
          placeholder="Find a destination folder..."
          phx-debounce="250"
          class={ui_field_class(size: "sm", class: "w-full")}
        />
      </form>
      <ul class="mt-3 divide-y divide-sr-line text-sm">
        <li class="flex items-center justify-between py-2">
          <span class="text-sr-muted">Top level (no folder)</span>
          <.ui_button
            type="button"
            size="xs"
            variant="neutral"
            phx-click="move"
            phx-value-to="root"
            phx-target={@myself}
          >
            Move here
          </.ui_button>
        </li>
        <li :for={choice <- @choices} class="flex items-center justify-between gap-2 py-2">
          <span class="min-w-0 truncate">
            <span class="text-sr-muted">{Enum.map_join(Enum.drop(choice.path, -1), " / ", & &1.name)}</span>
            <span class="font-medium text-sr-ink">{choice.name}</span>
          </span>
          <.ui_button
            type="button"
            size="xs"
            variant="neutral"
            phx-click="move"
            phx-value-to={choice.id}
            phx-target={@myself}
          >
            Move here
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
    </section>
    """
  end
end
