defmodule ServiceRadarWebNGWeb.Observability.StreamQueryModalComponent do
  @moduledoc """
  Top-layer modal dialog wrapping the visual SRQL Query Builder and a full-width
  SRQL editor for observability detail side streams (Alert stream, Log stream,
  Event stream).
  """

  use ServiceRadarWebNGWeb, :live_component

  import ServiceRadarWebNGWeb.SRQLComponents, only: [srql_query_builder: 1]

  alias ServiceRadarWebNGWeb.SRQL.Builder
  alias ServiceRadarWebNGWeb.SRQL.Catalog

  @impl true
  def update(assigns, socket) do
    entity = Map.get(assigns, :entity) || "alerts"
    incoming_query = normalize_query(Map.get(assigns, :query), entity)

    socket =
      socket
      |> assign(:id, assigns.id)
      |> assign(:title, Map.get(assigns, :title) || "Edit stream SRQL query")
      |> assign(:entity, entity)
      |> assign(:current_scope, Map.get(assigns, :current_scope))

    socket =
      if Map.get(socket.assigns, :initialized_query) == incoming_query do
        socket
      else
        init_builder_state(socket, incoming_query, entity)
      end

    {:ok, socket}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <dialog
      id={@id}
      data-role="stream-query-builder-modal"
      phx-hook="DialogTopLayer"
      data-cancel="close"
      data-cancel-target={@myself}
      class="sr-ui-modal sr-ui-modal-open"
      aria-label={@title}
    >
      <div class="flex max-h-[90vh] w-[calc(100vw-2rem)] max-w-5xl flex-col overflow-hidden rounded-xl border border-sr-line bg-sr-surface shadow-2xl">
        <div class="flex items-center justify-between gap-4 border-b border-sr-line px-5 py-3.5">
          <div class="min-w-0">
            <h2 class="text-base font-semibold text-sr-ink">{@title}</h2>
            <p class="text-xs text-sr-muted">
              Edit the stream SRQL query directly or compose filters with the visual query builder.
            </p>
          </div>
          <.ui_icon_button
            type="button"
            size="sm"
            aria-label="Close stream query builder"
            phx-click="close"
            phx-target={@myself}
          >
            <.icon name="hero-x-mark" class="size-4" />
          </.ui_icon_button>
        </div>

        <div class="min-h-0 flex-1 space-y-4 overflow-y-auto px-5 py-4">
          <form
            id={"#{@id}-raw-form"}
            phx-change="draft_change"
            phx-submit="apply_draft"
            phx-target={@myself}
            autocomplete="off"
            class="flex flex-col gap-2 sm:flex-row sm:items-center"
          >
            <label for={"#{@id}-query-input"} class="sr-only">SRQL query</label>
            <input
              id={"#{@id}-query-input"}
              type="text"
              name="q"
              value={@draft}
              data-dialog-autofocus
              placeholder={"in:#{@entity} time:last_7d"}
              class="input input-bordered h-9 min-w-0 flex-1 rounded-sr-control border border-sr-line bg-sr-canvas px-3 font-mono text-xs text-sr-ink focus:border-sr-brand focus:outline-none"
            />
            <div class="flex shrink-0 items-center gap-2">
              <.ui_button type="submit" size="sm" variant="primary">
                Apply to stream
              </.ui_button>
              <.ui_button
                type="button"
                size="sm"
                variant="ghost"
                phx-click="close"
                phx-target={@myself}
              >
                Cancel
              </.ui_button>
            </div>
          </form>

          <.srql_query_builder
            current_scope={@current_scope}
            supported={@builder_supported}
            sync={@builder_sync}
            builder={@builder}
            draft={@draft}
            mode_notice={@builder_mode_notice}
            target={@myself}
            locked_entity={@entity}
            run_label="Apply to stream"
          />
        </div>
      </div>
    </dialog>
    """
  end

  @impl true
  def handle_event("close", _params, socket) do
    send(self(), :stream_query_modal_closed)
    {:noreply, socket}
  end

  def handle_event("draft_change", %{"q" => q}, socket) when is_binary(q) do
    entity = socket.assigns.entity
    trimmed = String.trim(q)

    {supported, sync, builder} =
      case Builder.parse(trimmed) do
        {:ok, %{"entity" => ^entity} = parsed} ->
          {true, true, parsed}

        _ ->
          {false, false, socket.assigns.builder}
      end

    {:noreply,
     socket
     |> assign(:draft, q)
     |> assign(:builder_supported, supported)
     |> assign(:builder_sync, sync)
     |> assign(:builder, builder)}
  end

  def handle_event("draft_change", _params, socket), do: {:noreply, socket}

  def handle_event("apply_draft", params, socket) do
    raw =
      case params do
        %{"q" => q} when is_binary(q) -> String.trim(q)
        _ -> String.trim(socket.assigns.draft || "")
      end

    query = enforce_entity_query(raw, socket.assigns.entity)
    send(self(), {:stream_query_applied, query})
    {:noreply, socket}
  end

  def handle_event("srql_builder_change", params, socket) do
    entity = socket.assigns.entity

    builder_params =
      params
      |> Map.get("builder", %{})
      |> Map.put("entity", entity)

    previous = socket.assigns.builder
    {builder, _stripped} = Builder.update_meta(previous, builder_params)

    socket =
      socket
      |> assign(:builder, builder)
      |> assign(:builder_mode_notice, nil)

    socket =
      if socket.assigns.builder_supported and socket.assigns.builder_sync do
        assign(socket, :draft, Builder.build(builder))
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("srql_builder_add_filter", _params, socket) do
    entity = socket.assigns.entity
    builder = socket.assigns.builder
    config = Catalog.entity(entity)
    filters = builder |> Map.get("filters", []) |> List.wrap()

    field =
      case Builder.filter_fields_for(builder) || config.filter_fields do
        [first | _] -> first
        _ -> config.default_filter_field
      end

    boolean_fields = Map.get(config, :boolean_fields, [])
    default_op = Catalog.default_filter_op(config, field)
    default_value = if field in boolean_fields, do: "true", else: ""

    next_filter = %{"field" => field, "op" => default_op, "value" => default_value}
    updated_builder = Map.put(builder, "filters", filters ++ [next_filter])

    socket =
      socket
      |> assign(:builder, updated_builder)
      |> maybe_sync_draft()

    {:noreply, socket}
  end

  def handle_event("srql_builder_remove_filter", %{"idx" => raw_idx}, socket) do
    builder = socket.assigns.builder
    filters = builder |> Map.get("filters", []) |> List.wrap()

    index =
      case Integer.parse(to_string(raw_idx)) do
        {i, ""} -> i
        _ -> -1
      end

    updated_filters =
      filters
      |> Enum.with_index()
      |> Enum.reject(fn {_f, i} -> i == index end)
      |> Enum.map(fn {f, _i} -> f end)

    updated_builder = Map.put(builder, "filters", updated_filters)

    socket =
      socket
      |> assign(:builder, updated_builder)
      |> maybe_sync_draft()

    {:noreply, socket}
  end

  def handle_event("srql_builder_remove_filter", _params, socket), do: {:noreply, socket}

  def handle_event("srql_builder_apply", _params, socket) do
    query = Builder.build(socket.assigns.builder)

    {:noreply,
     socket
     |> assign(:builder_supported, true)
     |> assign(:builder_sync, true)
     |> assign(:draft, query)}
  end

  def handle_event("srql_builder_run", _params, socket) do
    query =
      if socket.assigns.builder_supported and socket.assigns.builder_sync do
        Builder.build(socket.assigns.builder)
      else
        enforce_entity_query(String.trim(socket.assigns.draft || ""), socket.assigns.entity)
      end

    send(self(), {:stream_query_applied, query})
    {:noreply, socket}
  end

  defp init_builder_state(socket, query, entity) do
    {supported, sync, builder} =
      case Builder.parse(query) do
        {:ok, %{"entity" => ^entity} = parsed} ->
          {true, true, parsed}

        _ ->
          {false, false, Builder.default_state(entity)}
      end

    socket
    |> assign(:initialized_query, query)
    |> assign(:draft, query)
    |> assign(:builder, builder)
    |> assign(:builder_supported, supported)
    |> assign(:builder_sync, sync)
    |> assign(:builder_mode_notice, nil)
  end

  defp maybe_sync_draft(socket) do
    if socket.assigns.builder_supported and socket.assigns.builder_sync do
      assign(socket, :draft, Builder.build(socket.assigns.builder))
    else
      socket
    end
  end

  defp normalize_query(q, entity) when is_binary(q) do
    case String.trim(q) do
      "" -> "in:#{entity}"
      trimmed -> trimmed
    end
  end

  defp normalize_query(_, entity), do: "in:#{entity}"

  defp enforce_entity_query("", entity), do: "in:#{entity}"

  defp enforce_entity_query(query, entity) do
    if String.contains?(query, "in:#{entity}") do
      query
    else
      "in:#{entity} #{query}"
    end
  end
end
