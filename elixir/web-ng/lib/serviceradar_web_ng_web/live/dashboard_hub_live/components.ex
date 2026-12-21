defmodule ServiceRadarWebNGWeb.DashboardHubLive.Components do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  attr :crumbs, :list, required: true

  def breadcrumbs(assigns) do
    ~H"""
    <nav
      id="catalog-breadcrumbs"
      aria-label="Folder"
      class="flex flex-wrap items-center gap-1 text-sm"
    >
      <.link patch={~p"/dashboards"} class="text-sr-muted hover:text-sr-brand">All dashboards</.link>
      <span :for={crumb <- @crumbs} class="flex items-center gap-1">
        <.icon name="hero-chevron-right" class="size-3 text-sr-muted" />
        <.link patch={~p"/dashboards?#{%{folder: crumb.id}}"} class="text-sr-ink hover:text-sr-brand">
          {crumb.name}
        </.link>
      </span>
    </nav>
    """
  end

  attr :path, :list, default: []

  def path_line(assigns) do
    ~H"""
    <p :if={@path != []} class="mt-1 truncate text-xs text-sr-muted">
      <.icon name="hero-folder" class="size-3" />
      {Enum.map_join(@path, " / ", & &1.name)}
    </p>
    """
  end

  attr :folders, :list, required: true
  attr :reorder?, :boolean, default: false
  attr :can_move?, :boolean, default: false

  def folder_list(assigns) do
    ~H"""
    <ul
      id="catalog-folders"
      class="divide-y divide-sr-line rounded-sr-surface border border-sr-line bg-sr-surface"
    >
      <li
        :for={folder <- @folders}
        id={"catalog-folder-#{folder.id}"}
        class="flex items-center justify-between gap-3 px-4 py-2"
      >
        <div class="min-w-0">
          <.link
            patch={folder.href}
            class="flex items-center gap-2 font-medium text-sr-ink hover:text-sr-brand"
          >
            <.icon name="hero-folder" class="size-4 text-sr-brand" />
            <span class="truncate">{folder.title}</span>
          </.link>
          <.path_line path={folder.path} />
        </div>
        <div class="flex shrink-0 items-center gap-1">
          <.ui_badge :if={folder.visibility != :shared} size="sm" variant="ghost">
            {folder.visibility}
          </.ui_badge>
          <.ui_badge :if={folder.variables != %{}} size="sm" variant="outline">
            {map_size(folder.variables)} vars
          </.ui_badge>
          <.ui_icon_button
            :if={@reorder? and folder.editable?}
            type="button"
            size="sm"
            variant="ghost"
            title="Move up"
            aria-label="Move up"
            phx-click="reorder_folder"
            phx-value-id={folder.id}
            phx-value-direction="up"
          >
            <.icon name="hero-arrow-up" class="size-4" />
          </.ui_icon_button>
          <.ui_icon_button
            :if={@reorder? and folder.editable?}
            type="button"
            size="sm"
            variant="ghost"
            title="Move down"
            aria-label="Move down"
            phx-click="reorder_folder"
            phx-value-id={folder.id}
            phx-value-direction="down"
          >
            <.icon name="hero-arrow-down" class="size-4" />
          </.ui_icon_button>
          <.ui_icon_button
            :if={@can_move? and folder.editable?}
            type="button"
            size="sm"
            variant="ghost"
            title="Move to folder"
            aria-label="Move to folder"
            phx-click="open_move"
            phx-value-type="folder"
            phx-value-id={folder.id}
            phx-value-title={folder.title}
          >
            <.icon name="hero-arrows-right-left" class="size-4" />
          </.ui_icon_button>
        </div>
      </li>
    </ul>
    """
  end

  attr :item, :map, required: true
  attr :can_move?, :boolean, default: false

  def dashboard_card(assigns) do
    ~H"""
    <article class="rounded-sr-surface border border-sr-line bg-sr-surface p-4 shadow-sr-surface">
      <div class="flex items-start justify-between gap-3">
        <div class="min-w-0">
          <div class="flex flex-wrap items-center gap-2">
            <.link
              navigate={@item.href}
              class="truncate font-semibold text-sr-ink outline-none hover:text-sr-brand focus-visible:ring-2 focus-visible:ring-sr-focus"
            >
              {@item.title}
            </.link>
            <.ui_badge size="sm" variant="ghost">{@item.kind_label}</.ui_badge>
            <.ui_badge :if={@item.default?} size="sm" variant="info">Default</.ui_badge>
          </div>
          <p class="mt-2 line-clamp-2 text-sm text-sr-muted">{@item.description}</p>
          <.path_line path={@item.path} />
          <p class="mt-2 font-mono text-xs text-sr-muted/80">{@item.href}</p>
        </div>
        <div class="flex shrink-0 gap-1">
          <.ui_icon_button
            type="button"
            size="sm"
            variant="ghost"
            title={if @item.favorite?, do: "Remove favorite", else: "Favorite"}
            aria-label={if @item.favorite?, do: "Remove favorite", else: "Favorite"}
            phx-click="toggle_favorite"
            phx-value-type={@item.type}
            phx-value-id={@item.id}
            phx-value-favorite={to_string(@item.favorite?)}
          >
            <.icon name={if @item.favorite?, do: "hero-star-solid", else: "hero-star"} class="size-4" />
          </.ui_icon_button>
          <.ui_icon_button
            type="button"
            size="sm"
            variant="ghost"
            title="Set as default"
            aria-label="Set as default"
            phx-click="set_default"
            phx-value-type={@item.type}
            phx-value-id={@item.id}
          >
            <.icon name="hero-bookmark" class="size-4" />
          </.ui_icon_button>
          <.ui_icon_button
            :if={@can_move? and @item.editable?}
            type="button"
            size="sm"
            variant="ghost"
            title="Move to folder"
            aria-label="Move to folder"
            phx-click="open_move"
            phx-value-type={@item.type}
            phx-value-id={Map.get(@item, :record_id, @item.id)}
            phx-value-title={@item.title}
          >
            <.icon name="hero-arrows-right-left" class="size-4" />
          </.ui_icon_button>
        </div>
      </div>
    </article>
    """
  end

  attr :title, :string, required: true
  attr :id, :string, required: true
  attr :items, :list, required: true
  attr :note, :string, default: nil
  attr :can_move?, :boolean, default: false

  def card_section(assigns) do
    ~H"""
    <section :if={@items != []} id={@id} class="space-y-3">
      <h2 class="text-sm font-semibold uppercase tracking-normal text-sr-muted">{@title}</h2>
      <p :if={@note} class="text-sm text-sr-muted">{@note}</p>
      <div class="grid grid-cols-1 gap-3 lg:grid-cols-2">
        <.dashboard_card :for={item <- @items} item={item} can_move?={@can_move?} />
      </div>
    </section>
    """
  end

  attr :page, :integer, required: true
  attr :more?, :boolean, required: true
  attr :params, :map, required: true

  def pager(assigns) do
    ~H"""
    <nav
      :if={@page > 0 or @more?}
      id="catalog-pager"
      class="flex items-center justify-between text-sm"
    >
      <.link
        :if={@page > 0}
        patch={~p"/dashboards?#{Map.put(@params, :page, @page - 1)}"}
        class="text-sr-brand"
      >
        Previous
      </.link>
      <span class="text-sr-muted">Page {@page + 1}</span>
      <.link
        :if={@more?}
        patch={~p"/dashboards?#{Map.put(@params, :page, @page + 1)}"}
        class="text-sr-brand"
      >
        Next
      </.link>
    </nav>
    """
  end

  attr :value, :string, default: ""
  attr :folder_id, :string, default: nil

  def search_form(assigns) do
    ~H"""
    <form id="catalog-search" phx-submit="search" class="flex flex-1 items-center gap-2">
      <input
        type="search"
        name="search"
        value={@value}
        placeholder="Search every folder and dashboard you can see..."
        class={ui_field_class(size: "sm", class: "w-full")}
      />
      <.ui_button type="submit" size="sm" variant="neutral">
        <.icon name="hero-magnifying-glass" class="size-4" /> Search
      </.ui_button>
    </form>
    """
  end
end
