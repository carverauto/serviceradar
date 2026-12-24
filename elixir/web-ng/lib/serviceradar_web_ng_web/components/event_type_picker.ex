defmodule ServiceRadarWebNGWeb.Components.EventTypePicker do
  @moduledoc """
  Searchable SRQL-driven event type (`log_name`) and source (`log_provider`)
  picker modal for the Observability Events pane.

  Mirrors `ServiceRadarWebNGWeb.Components.ServicePicker`: nothing is queried
  until the modal opens (never on a disconnected mount), each async query is
  token-guarded, and clicking Apply rewrites the Events pane's SRQL query with
  exact `log_name:` and/or `log_provider:` tokens.
  """

  use ServiceRadarWebNGWeb, :html

  alias Phoenix.LiveView
  alias ServiceRadarWebNGWeb.LogLive.EventSummary
  alias ServiceRadarWebNGWeb.Observability.EventFilter
  alias ServiceRadarWebNGWeb.ObservabilityPaths

  require LiveView

  @result_limit 50
  @async_name :event_type_picker
  @permission "observability.events.view"

  @facets [
    {"log_name", "Event types"},
    {"log_provider", "Sources"}
  ]

  @type option_row :: %{value: String.t(), count: non_neg_integer() | nil}

  @type state :: %{
          open?: boolean(),
          facet: String.t(),
          time_window: String.t(),
          search: String.t(),
          results: [option_row()],
          loading?: boolean(),
          error: String.t() | nil,
          selected_log_names: [String.t()],
          selected_log_providers: [String.t()],
          token: non_neg_integer(),
          notice: String.t() | nil
        }

  @doc "Maximum rows fetched per search."
  @spec result_limit() :: pos_integer()
  def result_limit, do: @result_limit

  @doc "The async task name routed to `handle_async/2`."
  @spec async_name() :: atom()
  def async_name, do: @async_name

  @doc "Closed picker state. Executes no queries."
  @spec initial_state() :: state()
  def initial_state do
    %{
      open?: false,
      facet: "log_name",
      time_window: "last_24h",
      search: "",
      results: [],
      loading?: false,
      error: nil,
      selected_log_names: [],
      selected_log_providers: [],
      token: 0,
      notice: nil
    }
  end

  @doc "Assign closed picker state on mount."
  @spec init(LiveView.Socket.t()) :: LiveView.Socket.t()
  def init(socket), do: Phoenix.Component.assign(socket, :event_type_picker, initial_state())

  @doc "True when `scope` may view observability events."
  @spec authorized?(term()) :: boolean()
  def authorized?(scope), do: ServiceRadarWebNG.RBAC.can?(scope, @permission)

  @doc "Builds the SRQL aggregation query listing seen values for `facet`."
  @spec facet_query(String.t(), String.t(), String.t()) :: String.t()
  def facet_query(facet, time_window, search) when facet in ["log_name", "log_provider"] do
    window = if is_binary(time_window) and time_window != "", do: time_window, else: "last_24h"

    filter_clause =
      case String.trim(search || "") do
        "" -> ""
        term -> ~s| #{facet}:"%#{escape_search(term)}%"|
      end

    ~s|in:events time:#{window}#{filter_clause} stats:"count() as total by #{facet}" sort:total:desc limit:#{@result_limit}|
  end

  @doc "Handles `event_type_picker_*` LiveView events."
  @spec handle_event(String.t(), map(), LiveView.Socket.t(), map()) :: LiveView.Socket.t()
  def handle_event(event, params, socket, context) do
    cond do
      not authorized?(socket.assigns[:current_scope]) ->
        socket
        |> close()
        |> LiveView.put_flash(:error, "You do not have permission to filter events.")

      event != "event_type_picker_open" and not current(socket).open? ->
        socket

      true ->
        do_handle_event(event, params, socket, context)
    end
  end

  defp do_handle_event("event_type_picker_open", _params, socket, %{query: query}) do
    time_window = EventSummary.effective_list_time(query || "")

    state = %{
      current(socket)
      | open?: true,
        facet: "log_name",
        time_window: time_window,
        search: "",
        results: [],
        error: nil,
        notice: nil,
        selected_log_names: EventFilter.selected_values(query, "log_name"),
        selected_log_providers: EventFilter.selected_values(query, "log_provider")
    }

    socket
    |> put_state(state)
    |> run_search()
  end

  defp do_handle_event("event_type_picker_facet", %{"facet" => facet}, socket, _context)
       when facet in ["log_name", "log_provider"] do
    socket
    |> update_state(&%{&1 | facet: facet, search: "", results: [], error: nil, notice: nil})
    |> run_search()
  end

  defp do_handle_event("event_type_picker_search", params, socket, _context) do
    search = params |> Map.get("search", "") |> to_string() |> String.slice(0, 255)

    socket
    |> update_state(&%{&1 | search: search, notice: nil})
    |> run_search()
  end

  # The key is not `value`: the browser sends a button's own (empty) value under that name.
  defp do_handle_event("event_type_picker_toggle", %{"name" => value}, socket, _context) when is_binary(value) do
    update_state(socket, &toggle(&1, value))
  end

  defp do_handle_event("event_type_picker_use_typed", _params, socket, _context) do
    update_state(socket, fn state -> select(state, String.trim(state.search)) end)
  end

  defp do_handle_event("event_type_picker_apply", _params, socket, context) do
    state = current(socket)
    patch_to(socket, context, state.selected_log_names, state.selected_log_providers)
  end

  defp do_handle_event("event_type_picker_clear", _params, socket, context) do
    patch_to(socket, context, [], [])
  end

  defp do_handle_event("event_type_picker_cancel", _params, socket, _context), do: close(socket)
  defp do_handle_event(_event, _params, socket, _context), do: socket

  @doc "Applies the `:event_type_picker` async result."
  @spec handle_async({:ok, term()} | {:exit, term()}, LiveView.Socket.t()) :: LiveView.Socket.t()
  def handle_async({:ok, {token, outcome}}, socket) do
    state = current(socket)

    if state.open? and token == state.token do
      put_state(socket, apply_outcome(state, outcome))
    else
      socket
    end
  end

  def handle_async({:exit, _reason}, socket) do
    state = current(socket)

    if state.open? do
      put_state(socket, %{state | loading?: false, error: "Event filter search failed."})
    else
      socket
    end
  end

  defp apply_outcome(state, {:ok, rows}) do
    %{state | results: rows, loading?: false, error: nil}
  end

  defp apply_outcome(state, {:error, :forbidden}) do
    %{state | results: [], loading?: false, error: "You do not have permission to list events."}
  end

  defp apply_outcome(state, {:error, _reason}) do
    %{state | results: [], loading?: false, error: "Event filter search failed."}
  end

  defp run_search(socket) do
    state = current(socket)
    token = state.token + 1
    facet = state.facet
    time_window = state.time_window
    search = state.search
    scope = socket.assigns[:current_scope]
    srql = srql_module()

    socket
    |> put_state(%{state | token: token, loading?: true, error: nil})
    |> LiveView.start_async(@async_name, fn ->
      {token, fetch(srql, scope, facet, time_window, search)}
    end)
  end

  defp fetch(srql, scope, facet, time_window, search) do
    query = facet_query(facet, time_window, search)

    case srql.query(query, %{scope: scope}) do
      {:ok, %{"results" => results}} when is_list(results) ->
        rows =
          results
          |> Enum.flat_map(fn row ->
            case Map.get(row, facet) do
              val when is_binary(val) and val != "" ->
                [%{value: val, count: parse_count(Map.get(row, "total"))}]

              _ ->
                []
            end
          end)
          |> Enum.take(@result_limit)

        {:ok, rows}

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, :invalid_response}
    end
  end

  defp parse_count(n) when is_integer(n) and n >= 0, do: n

  defp parse_count(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_count(_), do: nil

  defp toggle(state, value) do
    selected = selected_for_facet(state)

    if value in selected do
      put_selected(state, List.delete(selected, value), nil)
    else
      select(state, value)
    end
  end

  defp select(state, value) do
    selected = selected_for_facet(state)

    cond do
      value == "" or value in selected ->
        state

      length(selected) >= EventFilter.max_selection() ->
        %{state | notice: "A filter can select at most #{EventFilter.max_selection()} values."}

      true ->
        put_selected(state, selected ++ [value], nil)
    end
  end

  defp selected_for_facet(%{facet: "log_provider", selected_log_providers: list}), do: list
  defp selected_for_facet(%{selected_log_names: list}), do: list

  defp put_selected(%{facet: "log_provider"} = state, list, notice),
    do: %{state | selected_log_providers: list, notice: notice}

  defp put_selected(state, list, notice), do: %{state | selected_log_names: list, notice: notice}

  defp patch_to(socket, %{query: query} = context, log_names, log_providers) do
    base = if is_binary(query) and String.trim(query) != "", do: query, else: "in:events time:last_24h sort:time:desc"

    next_query =
      base
      |> EventFilter.put("log_name", log_names)
      |> EventFilter.put("log_provider", log_providers)

    params =
      context
      |> Map.get(:params, %{})
      |> Map.drop(["q", "cursor", "page", "limit", "tab"])
      |> Map.put("q", next_query)

    socket
    |> close()
    |> LiveView.push_patch(to: ObservabilityPaths.path("events", params))
  end

  defp close(socket), do: put_state(socket, %{initial_state() | token: current(socket).token})
  defp current(socket), do: Map.get(socket.assigns, :event_type_picker) || initial_state()
  defp put_state(socket, state), do: Phoenix.Component.assign(socket, :event_type_picker, state)
  defp update_state(socket, fun), do: put_state(socket, fun.(current(socket)))

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp escape_search(term) do
    term
    |> String.replace("\\", "\\\\")
    |> String.replace("\"", "\\\"")
  end

  @doc "Rows to render in the modal: selected items pinned first, then seen search results."
  @spec options(state()) :: [%{value: String.t(), count: non_neg_integer() | nil, selected?: boolean()}]
  def options(state) do
    selected = selected_for_facet(state)
    count_by_val = Map.new(state.results, &{&1.value, &1.count})

    pinned =
      Enum.map(selected, fn val ->
        %{value: val, count: Map.get(count_by_val, val), selected?: true}
      end)

    rest =
      state.results
      |> Enum.reject(&(&1.value in selected))
      |> Enum.map(&%{value: &1.value, count: &1.count, selected?: false})

    pinned ++ rest
  end

  defp offer_typed?(state) do
    typed = String.trim(state.search)
    selected = selected_for_facet(state)
    typed != "" and not state.loading? and is_nil(state.error) and state.results == [] and typed not in selected
  end

  # -- components -------------------------------------------------------------

  attr :id, :string, required: true
  attr :query, :string, default: ""
  attr :class, :any, default: nil

  @doc "The Events panel filter trigger button: `All events`, the one name, or `N event filters`."
  def event_type_picker_trigger(assigns) do
    assigns = assign(assigns, :label, EventFilter.trigger_label(assigns.query))

    ~H"""
    <.ui_button
      id={@id}
      type="button"
      phx-click="event_type_picker_open"
      variant="ghost"
      size="xs"
      class={["rounded-full max-w-[16rem]", @class]}
      title="Filter by seen event types or sources"
    >
      <.icon name="hero-funnel" class="size-4 shrink-0" />
      <span class="truncate text-xs">{@label}</span>
    </.ui_button>
    """
  end

  attr :picker, :map, required: true

  @doc "The searchable multi-select event filter modal. Renders nothing while closed."
  def event_type_picker(assigns) do
    picker = assigns.picker
    selected_current = selected_for_facet(picker)

    assigns =
      assigns
      |> assign(:facets, @facets)
      |> assign(:options, options(picker))
      |> assign(:offer_typed?, offer_typed?(picker))
      |> assign(:selected_count, length(selected_current))
      |> assign(:max_selection, EventFilter.max_selection())

    ~H"""
    <.ui_modal
      :if={@picker.open?}
      id="event-type-picker"
      size="md"
      on_cancel="event_type_picker_cancel"
    >
      <:title>Filter by event</:title>
      <div id="event-type-picker-body" class="space-y-3">
        <div class="flex items-center gap-1 rounded-sr-control border border-sr-line bg-sr-subtle/40 p-0.5">
          <.ui_button
            :for={{facet_key, facet_label} <- @facets}
            id={"event-type-picker-facet-#{facet_key}"}
            type="button"
            phx-click="event_type_picker_facet"
            phx-value-facet={facet_key}
            size="xs"
            variant={if @picker.facet == facet_key, do: "primary", else: "ghost"}
            class="flex-1"
          >
            {facet_label}
            <span
              :if={facet_selection_count(@picker, facet_key) > 0}
              class="ml-1 rounded-full bg-sr-bg/30 px-1.5 text-[10px]"
            >
              {facet_selection_count(@picker, facet_key)}
            </span>
          </.ui_button>
        </div>

        <form
          id="event-type-picker-search-form"
          phx-change="event_type_picker_search"
          phx-submit="event_type_picker_apply"
        >
          <label for="event-type-picker-search" class="sr-only">
            Search seen event types or sources
          </label>
          <input
            id="event-type-picker-search"
            type="search"
            name="search"
            value={@picker.search}
            placeholder={
              if(@picker.facet == "log_provider",
                do: "Search seen event sources (log_provider)",
                else: "Search seen event types (log_name)"
              )
            }
            autocomplete="off"
            maxlength="255"
            phx-debounce="150"
            data-dialog-autofocus
            class="w-full rounded-sr-control border border-sr-line bg-sr-surface px-3 py-2 text-sm text-sr-ink outline-none focus:border-sr-brand"
          />
        </form>

        <div class="flex items-center justify-between text-xs text-sr-muted">
          <span id="event-type-picker-count">
            {if @picker.loading?,
              do: "Searching...",
              else: "Showing #{length(@picker.results)} seen in #{@picker.time_window}"}
          </span>
          <span id="event-type-picker-selected-count">
            {@selected_count} / {@max_selection} selected
          </span>
        </div>

        <div
          :if={@picker.error}
          id="event-type-picker-error"
          role="alert"
          class="text-xs text-rose-600 dark:text-rose-400"
        >
          {@picker.error}
        </div>
        <div
          :if={@picker.notice}
          id="event-type-picker-notice"
          role="status"
          class="text-xs text-amber-700 dark:text-amber-400"
        >
          {@picker.notice}
        </div>

        <ul
          id="event-type-picker-options"
          role="listbox"
          aria-multiselectable="true"
          class="max-h-72 overflow-y-auto divide-y divide-sr-line/50 rounded-sr-control border border-sr-line"
        >
          <li
            :if={@options == [] and not @picker.loading? and not @offer_typed?}
            class="px-3 py-6 text-center text-xs text-sr-muted"
          >
            No matching events seen in this time window.
          </li>
          <li :for={opt <- @options}>
            <button
              type="button"
              phx-click="event_type_picker_toggle"
              phx-value-name={opt.value}
              role="option"
              aria-selected={to_string(opt.selected?)}
              class="flex w-full items-center justify-between gap-2 px-3 py-2 text-left text-sm hover:bg-sr-subtle/50"
            >
              <span class="flex min-w-0 items-center gap-2.5">
                <input
                  type="checkbox"
                  checked={opt.selected?}
                  tabindex="-1"
                  class="pointer-events-none size-4 shrink-0 rounded border-sr-line accent-sr-brand"
                />
                <span class="min-w-0 break-all font-mono text-xs text-sr-ink">{opt.value}</span>
              </span>
              <span
                :if={is_integer(opt.count)}
                class="shrink-0 rounded-full bg-sr-subtle px-2 py-0.5 font-mono text-[11px] text-sr-muted"
              >
                {opt.count}
              </span>
            </button>
          </li>
          <li :if={@offer_typed?}>
            <button
              type="button"
              phx-click="event_type_picker_use_typed"
              class="flex w-full items-center gap-2 px-3 py-2 text-left text-xs text-sr-brand hover:bg-sr-subtle/50"
            >
              <.icon name="hero-plus" class="size-4 shrink-0" />
              <span class="min-w-0 break-all">Filter by exact value &ldquo;{String.trim(
                @picker.search
              )}&rdquo;</span>
            </button>
          </li>
        </ul>

        <div class="flex items-center justify-end gap-2 pt-2">
          <.ui_button
            id="event-type-picker-clear"
            type="button"
            phx-click="event_type_picker_clear"
            size="sm"
            variant="ghost"
          >
            Clear
          </.ui_button>
          <.ui_button
            id="event-type-picker-cancel"
            type="button"
            phx-click="event_type_picker_cancel"
            size="sm"
            variant="ghost"
          >
            Cancel
          </.ui_button>
          <.ui_button
            id="event-type-picker-apply"
            type="button"
            phx-click="event_type_picker_apply"
            size="sm"
            variant="primary"
          >
            Apply
          </.ui_button>
        </div>
      </div>
    </.ui_modal>
    """
  end

  defp facet_selection_count(%{selected_log_names: list}, "log_name"), do: length(list)
  defp facet_selection_count(%{selected_log_providers: list}, "log_provider"), do: length(list)
  defp facet_selection_count(_, _), do: 0
end
