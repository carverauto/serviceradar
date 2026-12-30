defmodule ServiceRadarWebNGWeb.SRQLQueryPanel do
  @moduledoc """
  Shared `?q=` SRQL query execution helpers and clean result panel component
  for Tier 3 domain LiveViews.

  All queries execute through `ServiceRadarWebNGWeb.SRQL.Page` ->
  `ServiceRadarWebNG.SRQL` -> `SRQL.EntityAccess` RBAC. Result cells and row
  detail modals omit empty/`"unknown"` columns (preserving numeric `0` and
  boolean `false`), recursively decode JSON-encoded maps/lists into humanized
  sections/pills (zero raw JSON), and format timestamps via `<.user_time>`.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.SRQL.EntityAccess
  alias ServiceRadarWebNGWeb.SRQL.Catalog
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  @entity_alias_map %{
    # Security
    "security_findings" => "security_findings",
    "security_finding" => "security_findings",
    "findings" => "security_findings",
    "finding" => "security_findings",
    "scan_activity" => "scan_activity",
    "scan_activities" => "scan_activity",
    "security_scans" => "scan_activity",
    "scanner_activity" => "scan_activity",
    "dns_activity" => "dns_activity",
    "dns_activities" => "dns_activity",
    "dns_security_activity" => "dns_activity",
    "powerdns" => "dns_activity",
    "pdns" => "dns_activity",
    "security_events" => "security_events",
    "threat_intel_matches" => "threat_intel_matches",
    "threat_intel_match" => "threat_intel_matches",
    "ioc_matches" => "threat_intel_matches",
    "ioc_match" => "threat_intel_matches",
    # MTR diagnostics
    "mtr_traces" => "mtr_traces",
    "mtr_hops" => "mtr_hops",
    "mtr_hop_stats" => "mtr_hops",
    # Deduplication
    "deduplication_tasks" => "deduplication_tasks",
    "deduplication_task" => "deduplication_tasks",
    "dedup_tasks" => "deduplication_tasks",
    "identity_deduplication_tasks" => "deduplication_tasks",
    # Networks / Sweeps / Composite Checks
    "sweep_groups" => "sweep_groups",
    "sweep_group" => "sweep_groups",
    "sweeps" => "sweep_groups",
    "sweep_profiles" => "sweep_profiles",
    "sweep_profile" => "sweep_profiles",
    "scanner_profiles" => "sweep_profiles",
    "scanner_profile" => "sweep_profiles",
    "sweep_executions" => "sweep_executions",
    "sweep_execution" => "sweep_executions",
    "sweep_group_executions" => "sweep_executions",
    "sweep_results" => "sweep_results",
    "sweep_result" => "sweep_results",
    "sweep_host_results" => "sweep_results",
    "sweep_coverage" => "sweep_coverage",
    "sweep_coverage_daily" => "sweep_coverage",
    "device_sweep_overlap" => "device_sweep_overlap",
    "sweep_overlap" => "device_sweep_overlap",
    "composite_results" => "composite_results",
    "composite_check_results" => "composite_results",
    "composite_verdicts" => "composite_results",
    # Add-on & Plugin Fleet
    "addon_fleet" => "addon_fleet",
    "addon_fleets" => "addon_fleet",
    "addon_statuses" => "addon_statuses",
    "addon_status" => "addon_statuses",
    "plugin_fleet" => "plugin_fleet",
    "plugin_fleets" => "plugin_fleet"
  }

  @srql_events MapSet.new([
                 "srql_change",
                 "srql_submit",
                 "srql_reset",
                 "srql_paginate",
                 "srql_builder_toggle",
                 "srql_builder_change",
                 "srql_builder_apply",
                 "srql_builder_run",
                 "srql_builder_add_filter",
                 "srql_builder_remove_filter",
                 "srql_query_select_row",
                 "srql_query_close_modal"
               ])

  @optional_placeholder_keys MapSet.new([
                               "agent_id",
                               "gateway_id",
                               "if_index",
                               "partition",
                               "partition_id",
                               "poller_id",
                               "source"
                             ])

  @badge_keys MapSet.new([
                "severity",
                "severity_text",
                "status",
                "state",
                "category",
                "verdict",
                "health",
                "result",
                "status_name",
                "decision_kind",
                "last_decision_kind"
              ])

  @timestamp_keys MapSet.new([
                    "time",
                    "timestamp",
                    "event_timestamp",
                    "occurred_at",
                    "evaluated_at",
                    "started_at",
                    "completed_at",
                    "finished_at",
                    "reported_at",
                    "last_seen",
                    "first_seen",
                    "last_seen_at",
                    "first_seen_at",
                    "last_decided_at",
                    "resolved_at",
                    "inserted_at",
                    "updated_at",
                    "expires_at",
                    "day"
                  ])

  @preferred_column_order ~w(
    time timestamp occurred_at evaluated_at reported_at started_at last_decided_at last_seen updated_at inserted_at day
    severity severity_text status state category verdict health
    finding_title title message short_message name plugin_name addon_name
    indicator observed_ip target target_ip addr hostname device_uid
    hop_number avg_us loss_pct protocol
    log_provider source plugin_id addon_id agent_uid agent_id
    version assigned_version observed_version running_version
    sweep_group_id profile_name coverage_pct reason last_reason
  )

  @max_table_columns 7

  # -- LiveView lifecycle helpers -------------------------------------------

  @doc "Returns true when an event belongs to the topbar SRQL bar or query panel."
  def srql_event?(event) when is_binary(event), do: MapSet.member?(@srql_events, event)
  def srql_event?(_), do: false

  @doc "Extracts and trims the `?q=` query parameter, returning `nil` when absent or blank."
  def query_param(params) when is_map(params) do
    case Map.get(params, "q") do
      q when is_binary(q) ->
        case String.trim(q) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  def query_param(_), do: nil

  @doc "Resolves an SRQL query's `in:<entity>` token (including aliases) to its canonical entity id."
  def resolve_entity(query, default_entity) when is_binary(query) do
    case EntityAccess.extract_entity(query) do
      raw when is_binary(raw) and raw != "" ->
        normalized = raw |> String.trim() |> String.downcase()
        Map.get(@entity_alias_map, normalized, Catalog.entity(normalized).id)

      _ ->
        default_entity
    end
  end

  def resolve_entity(_query, default_entity), do: default_entity

  @doc "Returns true when the query targets one of the canonical `allowed_entities`."
  def matches_entity?(query, allowed_entities) when is_binary(query) and is_list(allowed_entities) do
    case EntityAccess.extract_entity(query) do
      raw when is_binary(raw) and raw != "" ->
        normalized = raw |> String.trim() |> String.downcase()
        canonical = Map.get(@entity_alias_map, normalized, Catalog.entity(normalized).id)
        canonical in allowed_entities

      _ ->
        false
    end
  end

  def matches_entity?(_query, _allowed_entities), do: false

  @doc "Initializes `SRQLPage` and query panel assigns on a LiveView socket."
  def init_srql(socket, default_entity, opts \\ []) when is_binary(default_entity) do
    socket
    |> SRQLPage.init(default_entity, opts)
    |> assign(:srql_query_active, false)
    |> assign(:srql_results, [])
    |> assign(:srql_selected_row, nil)
  end

  @doc """
  Syncs `SRQLPage` from `params`/`uri`. When `?q=` is present and matches one of
  `allowed_entities`, executes the query through `SRQLPage.load_list/5` into
  `@srql_results` and activates `@srql_query_active`.
  """
  def sync_query(socket, params, uri, allowed_entities, default_entity, opts \\ []) do
    query = query_param(params)
    active? = is_binary(query) and matches_entity?(query, allowed_entities)
    resolved_entity = if active?, do: resolve_entity(query, default_entity), else: default_entity

    srql =
      socket.assigns
      |> Map.get(:srql, %{})
      |> Map.put(:entity, resolved_entity)

    socket =
      socket
      |> assign(:srql, srql)
      |> assign(:srql_query_active, active?)
      |> assign(:srql_selected_row, nil)

    if active? do
      SRQLPage.load_list(socket, params, uri, :srql_results, opts)
    else
      socket
      |> SRQLPage.sync_from_params(params, uri, opts)
      |> assign(:srql_results, [])
      |> update(:srql, fn s -> Map.put(s, :loading, false) end)
    end
  end

  @doc "Delegates SRQL bar, builder, pagination, and row-detail modal events."
  def handle_srql_event(socket, "srql_query_select_row", %{"index" => raw_index}, _opts) do
    results = Map.get(socket.assigns, :srql_results) || []

    case parse_index(raw_index) do
      idx when is_integer(idx) and idx >= 0 ->
        assign(socket, :srql_selected_row, Enum.at(results, idx))

      _ ->
        socket
    end
  end

  def handle_srql_event(socket, "srql_query_close_modal", _params, _opts) do
    assign(socket, :srql_selected_row, nil)
  end

  def handle_srql_event(socket, "srql_paginate", params, opts) do
    socket
    |> assign(:srql_selected_row, nil)
    |> SRQLPage.handle_event("srql_paginate", params, opts)
  end

  def handle_srql_event(socket, event, params, opts) do
    SRQLPage.handle_event(socket, event, params, opts)
  end

  # -- Presenter helpers (pure, zero raw JSON) ------------------------------

  @doc """
  Computes ordered visible table columns, omitting any column whose values
  across all rows are empty (or placeholder `"unknown"` on optional metadata
  keys). Numeric `0`/`0.0` and boolean `false` are always preserved.
  """
  def visible_columns(rows, max_columns \\ @max_table_columns)

  def visible_columns([], _max_columns), do: []

  def visible_columns(rows, max_columns) when is_list(rows) do
    all_keys =
      rows
      |> Enum.flat_map(fn
        %{} = row -> Map.keys(row)
        _ -> []
      end)
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    non_empty_keys =
      Enum.filter(all_keys, fn key ->
        Enum.any?(rows, fn
          %{} = row -> present_value?(key, get_value(row, key))
          _ -> false
        end)
      end)

    rank_index =
      @preferred_column_order
      |> Enum.with_index()
      |> Map.new()

    non_empty_keys
    |> Enum.sort_by(fn key -> {Map.get(rank_index, key, 10_000), key} end)
    |> maybe_take(max_columns)
  end

  defp maybe_take(keys, :all), do: keys
  defp maybe_take(keys, max) when is_integer(max) and max > 0, do: Enum.take(keys, max)
  defp maybe_take(keys, _), do: keys

  @doc "Returns true if a value is meaningful for display (preserves `0` and `false`)."
  def present_value?(_key, nil), do: false
  def present_value?(_key, false), do: true
  def present_value?(_key, true), do: true
  def present_value?(_key, value) when is_number(value), do: true
  def present_value?(_key, []), do: false
  def present_value?(_key, %{} = map), do: map_size(map) > 0

  def present_value?(key, value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        false

      MapSet.member?(@optional_placeholder_keys, key) and String.downcase(trimmed) == "unknown" ->
        false

      String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[") ->
        case decode_json(trimmed) do
          {:ok, decoded} -> present_value?(key, decoded)
          :error -> true
        end

      true ->
        true
    end
  end

  def present_value?(_key, _value), do: true

  @doc """
  Recursively decodes JSON-encoded strings inside maps/lists into structured
  display values so no raw JSON (`{...}` or `[...]`) leaks into UI text.
  """
  def decode_structured(%DateTime{} = dt), do: dt
  def decode_structured(%NaiveDateTime{} = ndt), do: ndt

  def decode_structured(%{} = map) when not is_struct(map) do
    Map.new(map, fn {k, v} -> {to_string(k), decode_structured(v)} end)
  end

  def decode_structured(list) when is_list(list) do
    Enum.map(list, &decode_structured/1)
  end

  def decode_structured(value) when is_binary(value) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[") do
      case decode_json(trimmed) do
        {:ok, decoded} when is_map(decoded) or is_list(decoded) -> decode_structured(decoded)
        _ -> trimmed
      end
    else
      value
    end
  end

  def decode_structured(value), do: value

  @doc "Formats a column key into a clean human-readable label."
  def humanize_key(key) do
    key
    |> to_string()
    |> String.replace("_", " ")
    |> String.split(~r/\s+/, trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  @doc "Returns true when a key/value pair represents a timestamp compatible with `<.user_time>`."
  def timestamp_field?(key, value) do
    key_str = to_string(key)

    cond do
      match?(%DateTime{}, value) or match?(%NaiveDateTime{}, value) ->
        true

      MapSet.member?(@timestamp_keys, key_str) and is_binary(value) and value != "" ->
        not is_nil(normalize_user_time(value))

      (String.ends_with?(key_str, "_at") or String.ends_with?(key_str, "_time")) and is_binary(value) ->
        not is_nil(normalize_user_time(value))

      true ->
        false
    end
  end

  defp normalize_user_time(%DateTime{} = dt), do: dt
  defp normalize_user_time(%NaiveDateTime{} = ndt), do: ndt

  defp normalize_user_time(value) when is_binary(value) do
    trimmed = String.trim(value)

    case DateTime.from_iso8601(trimmed) do
      {:ok, dt, _offset} ->
        dt

      _ ->
        case NaiveDateTime.from_iso8601(trimmed) do
          {:ok, ndt} -> DateTime.from_naive!(ndt, "Etc/UTC")
          _ -> nil
        end
    end
  end

  defp normalize_user_time(_), do: nil

  @doc "Returns true when a key renders as a severity/status badge."
  def badge_field?(key), do: MapSet.member?(@badge_keys, to_string(key))

  # -- UI Component ---------------------------------------------------------

  attr :id, :string, default: "srql-query-panel"
  attr :srql, :map, required: true
  attr :rows, :list, default: []
  attr :selected_row, :any, default: nil
  attr :clear_path, :string, required: true
  attr :timezone, :string, default: "Etc/UTC"
  attr :title, :string, default: "SRQL Query Results"

  def srql_query_panel(assigns) do
    columns = visible_columns(assigns.rows, @max_table_columns)
    pagination = Map.get(assigns.srql, :pagination) || %{}
    prev_cursor = pagination["prev_cursor"] || pagination[:prev_cursor]
    next_cursor = pagination["next_cursor"] || pagination[:next_cursor]
    entity = Map.get(assigns.srql, :entity) || "results"
    query = Map.get(assigns.srql, :query) || ""
    loading = Map.get(assigns.srql, :loading, false)
    error = Map.get(assigns.srql, :error)

    detail_entries =
      case assigns.selected_row do
        %{} = row ->
          visible_detail_entries(row)

        _ ->
          []
      end

    assigns =
      assigns
      |> assign(:columns, columns)
      |> assign(:prev_cursor, prev_cursor)
      |> assign(:next_cursor, next_cursor)
      |> assign(:entity, entity)
      |> assign(:query, query)
      |> assign(:loading, loading)
      |> assign(:error, error)
      |> assign(:detail_entries, detail_entries)

    ~H"""
    <section id={@id} class="space-y-4">
      <.ui_panel id={"#{@id}-card"}>
        <:header>
          <div class="flex w-full flex-wrap items-center justify-between gap-3">
            <div class="min-w-0 space-y-1">
              <div class="flex flex-wrap items-center gap-2">
                <h2 class="text-sm font-semibold text-sr-ink">{@title}</h2>
                <.ui_badge size="xs" variant="info">{humanize_key(@entity)}</.ui_badge>
                <.ui_badge :if={!@loading && is_nil(@error)} size="xs" variant="ghost">
                  {length(@rows)} {if length(@rows) == 1, do: "row", else: "rows"}
                </.ui_badge>
              </div>
              <p class="truncate font-mono text-xs text-sr-muted" data-testid="srql-active-query">
                {@query}
              </p>
            </div>
            <.ui_button
              id={"#{@id}-clear"}
              patch={@clear_path}
              size="xs"
              variant="outline"
            >
              <.icon name="hero-x-mark" class="size-3.5" /> Clear filter
            </.ui_button>
          </div>
        </:header>

        <.ui_alert
          :if={@error}
          id={"#{@id}-error"}
          variant="error"
          data-testid="srql-query-error"
        >
          {@error}
        </.ui_alert>

        <div
          :if={@loading && is_nil(@error)}
          id={"#{@id}-loading"}
          class="flex items-center gap-2 py-6 text-sm text-sr-muted"
          role="status"
        >
          <.ui_spinner size="sm" /> Executing SRQL query…
        </div>

        <div
          :if={!@loading && is_nil(@error) && @rows == []}
          id={"#{@id}-empty"}
          class="py-8 text-center text-sm text-sr-muted"
        >
          No results matched this query.
        </div>

        <div
          :if={!@loading && is_nil(@error) && @rows != []}
          class="sr-ui-table-shell overflow-x-auto"
          tabindex="0"
          role="region"
          aria-label={@title}
        >
          <table class={ui_table_class(size: "sm", zebra: true)}>
            <thead>
              <tr class="text-xs uppercase tracking-wide text-sr-muted">
                <th :for={col <- @columns} class="whitespace-nowrap">{humanize_key(col)}</th>
                <th class="w-16 text-right">Details</th>
              </tr>
            </thead>
            <tbody>
              <tr
                :for={{row, idx} <- Enum.with_index(@rows)}
                id={"#{@id}-row-#{idx}"}
                class="cursor-pointer transition-colors hover:bg-sr-subtle/60"
                phx-click="srql_query_select_row"
                phx-value-index={idx}
              >
                <td :for={col <- @columns} class="max-w-xs align-top text-xs">
                  <.cell_value
                    id={"#{@id}-r#{idx}-#{dom_segment(col)}"}
                    field={col}
                    value={get_value(row, col)}
                    timezone={@timezone}
                  />
                </td>
                <td class="text-right align-top">
                  <.ui_button
                    type="button"
                    size="xs"
                    variant="ghost"
                    phx-click="srql_query_select_row"
                    phx-value-index={idx}
                    aria-label={"Inspect row #{idx + 1}"}
                  >
                    View
                  </.ui_button>
                </td>
              </tr>
            </tbody>
          </table>
        </div>

        <div
          :if={@prev_cursor || @next_cursor}
          class="flex items-center justify-end gap-2 border-t border-sr-line pt-3"
        >
          <.ui_button
            :if={@prev_cursor}
            id={"#{@id}-prev"}
            type="button"
            size="xs"
            variant="outline"
            phx-click="srql_paginate"
            phx-value-cursor={@prev_cursor}
          >
            <.icon name="hero-chevron-left" class="size-3.5" /> Previous
          </.ui_button>
          <.ui_button
            :if={@next_cursor}
            id={"#{@id}-next"}
            type="button"
            size="xs"
            variant="outline"
            phx-click="srql_paginate"
            phx-value-cursor={@next_cursor}
          >
            Next <.icon name="hero-chevron-right" class="size-3.5" />
          </.ui_button>
        </div>
      </.ui_panel>

      <.ui_modal
        id={"#{@id}-detail-modal"}
        open={not is_nil(@selected_row)}
        size="xl"
        on_cancel="srql_query_close_modal"
      >
        <:title>
          <span class="text-base font-semibold text-sr-ink">
            {humanize_key(@entity)} Details
          </span>
        </:title>

        <div class="grid gap-3 sm:grid-cols-2" data-testid="srql-detail-fields">
          <div
            :for={{key, val} <- @detail_entries}
            class={[
              "min-w-0 rounded-sr-control border border-sr-line bg-sr-subtle/40 p-3",
              wide_entry?(val) && "sm:col-span-2"
            ]}
          >
            <div class="text-[11px] font-semibold uppercase tracking-wider text-sr-muted">
              {humanize_key(key)}
            </div>
            <div class="mt-1.5 text-sm text-sr-ink">
              <.structured_value
                id={"#{@id}-modal-#{dom_segment(key)}"}
                field={key}
                value={val}
                timezone={@timezone}
              />
            </div>
          </div>
        </div>

        <:actions>
          <.ui_button
            type="button"
            size="sm"
            variant="outline"
            phx-click="srql_query_close_modal"
          >
            Close
          </.ui_button>
        </:actions>
      </.ui_modal>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :field, :string, required: true
  attr :value, :any, default: nil
  attr :timezone, :string, required: true

  defp cell_value(assigns) do
    decoded = decode_structured(assigns.value)
    assigns = assign(assigns, :decoded, decoded)

    ~H"""
    <%= cond do %>
      <% not present_value?(@field, @decoded) -> %>
        <span class="text-sr-muted">—</span>
      <% timestamp_field?(@field, @decoded) -> %>
        <.user_time
          id={@id}
          value={normalize_user_time(@decoded)}
          timezone={@timezone}
          style={:compact}
          class="whitespace-nowrap font-mono text-xs text-sr-ink"
        />
      <% badge_field?(@field) -> %>
        <.ui_badge size="xs" variant={badge_variant_for(@decoded)}>
          {format_scalar(@decoded)}
        </.ui_badge>
      <% is_map(@decoded) and not is_struct(@decoded) -> %>
        <.map_pills id={@id} map={@decoded} timezone={@timezone} />
      <% is_list(@decoded) -> %>
        <.list_pills id={@id} list={@decoded} timezone={@timezone} />
      <% is_boolean(@decoded) -> %>
        <.ui_badge size="xs" variant={if(@decoded, do: "success", else: "ghost")}>
          {if(@decoded, do: "true", else: "false")}
        </.ui_badge>
      <% is_number(@decoded) -> %>
        <span class="font-mono tabular-nums text-sr-ink">{format_scalar(@decoded)}</span>
      <% true -> %>
        <span class="block truncate text-sr-ink" title={format_scalar(@decoded)}>
          {format_scalar(@decoded)}
        </span>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :field, :string, required: true
  attr :value, :any, default: nil
  attr :timezone, :string, required: true

  defp structured_value(assigns) do
    decoded = decode_structured(assigns.value)
    assigns = assign(assigns, :decoded, decoded)

    ~H"""
    <%= cond do %>
      <% not present_value?(@field, @decoded) -> %>
        <span class="text-sr-muted">—</span>
      <% timestamp_field?(@field, @decoded) -> %>
        <.user_time
          id={@id}
          value={normalize_user_time(@decoded)}
          timezone={@timezone}
          style={:full}
          class="font-mono text-xs text-sr-ink"
        />
      <% badge_field?(@field) -> %>
        <.ui_badge size="sm" variant={badge_variant_for(@decoded)}>
          {format_scalar(@decoded)}
        </.ui_badge>
      <% is_map(@decoded) and not is_struct(@decoded) -> %>
        <dl class="grid gap-2 sm:grid-cols-2">
          <div
            :for={{k, v} <- sorted_map_entries(@decoded)}
            class="min-w-0 rounded-sr-small border border-sr-line bg-sr-surface px-2.5 py-2"
          >
            <dt class="text-[10px] font-semibold uppercase tracking-wide text-sr-muted">
              {humanize_key(k)}
            </dt>
            <dd class="mt-0.5 break-words text-xs text-sr-ink">
              <.structured_value
                id={"#{@id}-#{dom_segment(k)}"}
                field={to_string(k)}
                value={v}
                timezone={@timezone}
              />
            </dd>
          </div>
        </dl>
      <% is_list(@decoded) -> %>
        <div class="flex flex-wrap gap-1.5">
          <span
            :for={{item, idx} <- Enum.with_index(@decoded)}
            class="inline-flex max-w-full items-center rounded-sr-small border border-sr-line bg-sr-surface px-2 py-0.5 text-xs text-sr-ink"
          >
            <%= if is_map(item) and not is_struct(item) do %>
              <.map_summary_inline id={"#{@id}-item-#{idx}"} map={item} timezone={@timezone} />
            <% else %>
              <span class="break-all">{format_scalar(item)}</span>
            <% end %>
          </span>
        </div>
      <% is_boolean(@decoded) -> %>
        <.ui_badge size="xs" variant={if(@decoded, do: "success", else: "ghost")}>
          {if(@decoded, do: "true", else: "false")}
        </.ui_badge>
      <% is_number(@decoded) -> %>
        <span class="font-mono tabular-nums text-sr-ink">{format_scalar(@decoded)}</span>
      <% true -> %>
        <span class="break-words text-sr-ink">{format_scalar(@decoded)}</span>
    <% end %>
    """
  end

  attr :id, :string, required: true
  attr :map, :map, required: true
  attr :timezone, :string, required: true

  defp map_pills(assigns) do
    all_entries = sorted_map_entries(assigns.map)
    entries = Enum.take(all_entries, 3)
    overflow = max(length(all_entries) - length(entries), 0)

    assigns =
      assigns
      |> assign(:entries, entries)
      |> assign(:overflow, overflow)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <span
        :for={{k, v} <- @entries}
        class="inline-flex max-w-[14rem] items-center gap-1 rounded-sr-small border border-sr-line bg-sr-subtle px-1.5 py-0.5 text-[11px]"
      >
        <span class="font-medium text-sr-muted">{humanize_key(k)}:</span>
        <%= if timestamp_field?(k, v) do %>
          <.user_time
            id={"#{@id}-#{dom_segment(k)}"}
            value={normalize_user_time(v)}
            timezone={@timezone}
            style={:compact}
            class="truncate font-mono text-[11px] text-sr-ink"
          />
        <% else %>
          <span class="truncate text-sr-ink">{summarize_nested(v)}</span>
        <% end %>
      </span>
      <span :if={@overflow > 0} class="text-[11px] text-sr-muted">+{@overflow}</span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :list, :list, required: true
  attr :timezone, :string, required: true

  defp list_pills(assigns) do
    items = Enum.take(assigns.list, 3)
    overflow = max(length(assigns.list) - length(items), 0)

    assigns =
      assigns
      |> assign(:items, items)
      |> assign(:overflow, overflow)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <span
        :for={{item, idx} <- Enum.with_index(@items)}
        class="inline-flex max-w-[12rem] items-center rounded-sr-small border border-sr-line bg-sr-subtle px-1.5 py-0.5 text-[11px] text-sr-ink"
      >
        <%= if timestamp_field?("item", item) do %>
          <.user_time
            id={"#{@id}-i#{idx}"}
            value={normalize_user_time(item)}
            timezone={@timezone}
            style={:compact}
            class="truncate font-mono text-[11px] text-sr-ink"
          />
        <% else %>
          <span class="truncate">{summarize_nested(item)}</span>
        <% end %>
      </span>
      <span :if={@overflow > 0} class="text-[11px] text-sr-muted">+{@overflow}</span>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :map, :map, required: true
  attr :timezone, :string, required: true

  defp map_summary_inline(assigns) do
    entries =
      assigns.map
      |> sorted_map_entries()
      |> Enum.filter(fn {k, v} -> present_value?(to_string(k), v) end)

    assigns = assign(assigns, :entries, entries)

    ~H"""
    <span class="break-words">
      <%= for {{k, v}, idx} <- Enum.with_index(@entries) do %>
        <span :if={idx > 0} class="mx-1 text-sr-muted">·</span>
        <span class="text-sr-muted">{humanize_key(k)}:</span>
        <%= if timestamp_field?(k, v) do %>
          <.user_time
            id={"#{@id}-#{dom_segment(k)}-#{idx}"}
            value={normalize_user_time(v)}
            timezone={@timezone}
            style={:compact}
            class="ml-0.5 font-mono text-xs text-sr-ink"
          />
        <% else %>
          <span class="ml-0.5 text-sr-ink">{summarize_nested(v)}</span>
        <% end %>
      <% end %>
    </span>
    """
  end

  # -- Private utilities ----------------------------------------------------

  defp visible_detail_entries(row) do
    row
    |> Enum.map(fn {k, v} -> {to_string(k), decode_structured(v)} end)
    |> Enum.filter(fn {k, v} -> present_value?(k, v) end)
    |> Enum.sort_by(fn {k, _v} -> k end)
  end

  defp sorted_map_entries(map) do
    map
    |> Enum.map(fn {k, v} -> {to_string(k), v} end)
    |> Enum.filter(fn {k, v} -> present_value?(k, v) end)
    |> Enum.sort_by(fn {k, _v} -> k end)
  end

  defp summarize_nested(%{} = map) when not is_struct(map) do
    map
    |> sorted_map_entries()
    |> Enum.take(2)
    |> Enum.map_join(", ", fn {k, v} -> "#{humanize_key(k)}: #{summarize_nested(v)}" end)
  end

  defp summarize_nested(list) when is_list(list) do
    case length(list) do
      0 -> "none"
      1 -> summarize_nested(hd(list))
      n -> "#{n} items"
    end
  end

  defp summarize_nested(value), do: format_scalar(value)

  defp wide_entry?(%{} = map) when not is_struct(map), do: map_size(map) > 1
  defp wide_entry?(list) when is_list(list), do: length(list) > 2
  defp wide_entry?(value) when is_binary(value), do: String.length(value) > 80
  defp wide_entry?(_), do: false

  defp format_scalar(nil), do: "—"
  defp format_scalar(true), do: "true"
  defp format_scalar(false), do: "false"
  defp format_scalar(value) when is_integer(value), do: Integer.to_string(value)

  defp format_scalar(value) when is_float(value) do
    if value == trunc(value),
      do: :erlang.float_to_binary(value, decimals: 1),
      else: :erlang.float_to_binary(value, [:compact, decimals: 4])
  end

  defp format_scalar(value) when is_binary(value), do: value
  defp format_scalar(value) when is_atom(value), do: Atom.to_string(value)
  defp format_scalar(%Date{} = date), do: Date.to_iso8601(date)
  defp format_scalar(%DateTime{}), do: "timestamp"
  defp format_scalar(%NaiveDateTime{}), do: "timestamp"
  defp format_scalar(other), do: to_string(other)

  defp get_value(row, key) when is_map(row) do
    case Map.fetch(row, key) do
      {:ok, val} ->
        val

      :error ->
        Enum.find_value(row, fn
          {k, v} when is_atom(k) -> if Atom.to_string(k) == key, do: v
          _ -> nil
        end)
    end
  end

  defp get_value(_, _), do: nil

  defp decode_json(binary) do
    case Jason.decode(binary) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> :error
    end
  end

  defp parse_index(idx) when is_integer(idx), do: idx

  defp parse_index(idx) when is_binary(idx) do
    case Integer.parse(idx) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp parse_index(_), do: nil

  defp dom_segment(value) do
    value
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_-]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "field"
      seg -> seg
    end
  end
end
