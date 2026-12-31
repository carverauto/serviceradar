defmodule ServiceRadarWebNGWeb.Security.VisibilityLive.Index do
  @moduledoc """
  Fleet-wide passive visibility and protocol inventory workbench at `/security/visibility`.

  Backed by `ServiceRadar.Inventory.PassiveVisibility` (same domain service as
  `/api/v1/visibility/*`). Enforces `devices.view` on mount, param changes, and
  events, and passes `include_profiles` based on `visibility_profiles:read`.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Inventory.DpiProtocolCatalog
  alias ServiceRadar.Inventory.PassiveVisibility
  alias ServiceRadarWebNG.RBAC

  @permission "devices.view"
  @tabs [
    {"protocols", "Observed L7 Protocols"},
    {"classification", "Classification Coverage"},
    {"fingerprints", "Fingerprint Pivot"},
    {"sensors", "Sensor Vantage"},
    {"changes", "Recent Changes"}
  ]
  @valid_tabs Enum.map(@tabs, &elem(&1, 0))
  @fingerprint_kinds [
    {"ja4", "JA4 (TLS)"},
    {"hassh", "HASSH (SSH)"},
    {"passive_os", "Passive OS"},
    {"ja4s", "JA4S (read-if-present)"}
  ]
  @valid_kinds Enum.map(@fingerprint_kinds, &elem(&1, 0))
  @time_windows ~w(1h 6h 24h 7d 30d all)
  @category_options [
    {"", "All"},
    {"it", "IT"},
    {"management", "Management"},
    {"iot_media", "IoT / Media"},
    {"ot_ics", "OT / ICS"},
    {"discovery", "Discovery"},
    {"other", "Other"}
  ]
  @default_limit 50

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Passive Visibility")
     |> assign(:tab, "protocols")
     |> assign(:time_window, "7d")
     |> assign(:partition, default_partition(socket.assigns[:current_scope]))
     |> assign(:category, "")
     |> assign(:search, "")
     |> assign(:fingerprint_kind, "ja4")
     |> assign(:offset, 0)
     |> assign(:limit, @default_limit)
     |> assign(:summary, nil)
     |> assign(:tab_data, nil)
     |> assign(:loading, true)
     |> assign(:load_error, nil)
     |> assign(:can_read_profiles, false)
     |> assign(:can_write_profiles, false)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, @permission) do
      socket =
        socket
        |> assign(:can_read_profiles, RBAC.can?(scope, "visibility_profiles:read"))
        |> assign(:can_write_profiles, RBAC.can?(scope, "visibility_profiles:write"))
        |> assign_query_params(params)

      if connected?(socket) do
        {:noreply, start_load(socket)}
      else
        {:noreply, assign(socket, :loading, true)}
      end
    else
      {:noreply,
       socket
       |> put_flash(:error, "Not authorized to view passive visibility inventory")
       |> push_navigate(to: ~p"/dashboard")}
    end
  end

  @impl true
  def handle_event(event, params, socket) do
    if RBAC.can?(socket.assigns.current_scope, @permission) do
      {:noreply, handle_authorized(event, params, socket)}
    else
      {:noreply, put_flash(socket, :error, "Not authorized")}
    end
  end

  defp handle_authorized("filter_protocols", params, socket) do
    push_patch(socket,
      to:
        visibility_path(socket.assigns, %{
          "tab" => "protocols",
          "search" => clean_param(params["search"]) || "",
          "category" => clean_param(params["category"]) || "",
          "offset" => 0
        })
    )
  end

  defp handle_authorized("filter_fingerprints", params, socket) do
    push_patch(socket,
      to:
        visibility_path(socket.assigns, %{
          "tab" => "fingerprints",
          "kind" => normalize_kind(params["kind"] || socket.assigns.fingerprint_kind),
          "search" => clean_param(params["search"]) || "",
          "offset" => 0
        })
    )
  end

  defp handle_authorized("change_time", %{"time" => time}, socket) do
    push_patch(socket,
      to: visibility_path(socket.assigns, %{"time" => normalize_time(time), "offset" => 0})
    )
  end

  defp handle_authorized("retry", _params, socket) do
    start_load(socket)
  end

  defp handle_authorized(_event, _params, socket), do: socket

  @impl true
  def handle_async(:load_visibility, {:ok, {:ok, summary, tab, tab_data}}, socket) do
    if tab == socket.assigns.tab do
      {:noreply,
       socket
       |> assign(:summary, summary)
       |> assign(:tab_data, tab_data)
       |> assign(:loading, false)
       |> assign(:load_error, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:load_visibility, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:loading, false)
     |> assign(:load_error, format_error(reason))}
  end

  def handle_async(:load_visibility, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:loading, false)
     |> assign(:load_error, "Passive visibility query failed.")}
  end

  defp start_load(socket) do
    scope = socket.assigns.current_scope
    svc = service()
    tab = socket.assigns.tab
    can_read_profiles = socket.assigns.can_read_profiles

    opts = [
      partition: socket.assigns.partition,
      time: socket.assigns.time_window,
      category: blank_to_nil(socket.assigns.category),
      search: blank_to_nil(socket.assigns.search),
      kind: socket.assigns.fingerprint_kind,
      limit: socket.assigns.limit,
      offset: socket.assigns.offset,
      include_profiles: can_read_profiles
    ]

    socket
    |> assign(:loading, true)
    |> assign(:load_error, nil)
    |> start_async(:load_visibility, fn ->
      with {:ok, summary} <- svc.summary(scope, opts),
           {:ok, tab_data} <- load_tab(svc, tab, scope, opts) do
        {:ok, summary, tab, tab_data}
      end
    end)
  end

  defp load_tab(svc, "protocols", scope, opts), do: svc.protocols(scope, opts)
  defp load_tab(svc, "classification", scope, opts), do: svc.classification(scope, opts)
  defp load_tab(svc, "fingerprints", scope, opts), do: svc.fingerprints(scope, opts)
  defp load_tab(svc, "sensors", scope, opts), do: svc.sensors(scope, opts)
  defp load_tab(svc, "changes", scope, opts), do: svc.changes(scope, opts)

  defp assign_query_params(socket, params) do
    tab = normalize_tab(params["tab"])
    time_window = normalize_time(params["time"])
    partition = clean_param(params["partition"]) || default_partition(socket.assigns[:current_scope])
    category = clean_param(params["category"]) || ""
    search = clean_param(params["search"]) || ""
    kind = normalize_kind(params["kind"])
    offset = parse_offset(params["offset"])

    socket
    |> assign(:tab, tab)
    |> assign(:time_window, time_window)
    |> assign(:partition, partition)
    |> assign(:category, category)
    |> assign(:search, search)
    |> assign(:fingerprint_kind, kind)
    |> assign(:offset, offset)
  end

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:tabs, @tabs)
      |> assign(:time_windows, @time_windows)
      |> assign(:category_options, @category_options)
      |> assign(:fingerprint_kinds, @fingerprint_kinds)
      |> assign(:timezone, user_timezone(assigns.current_scope))

    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path="/security/visibility"
      page_title={@page_title}
    >
      <div
        id="passive-visibility-workbench"
        class="mx-auto w-full max-w-7xl min-w-0 space-y-6 pb-24 lg:pb-6"
      >
        <div class="flex flex-wrap items-start justify-between gap-4">
          <div class="min-w-0">
            <p class="text-[11px] font-semibold uppercase tracking-wider text-sr-brand">
              Security &middot; Passive Visibility
            </p>
            <h1 class="mt-1 text-2xl font-semibold text-sr-ink">
              Passive Visibility &amp; Protocol Inventory
            </h1>
            <p class="mt-1 max-w-3xl text-sm text-sr-muted">
              Fleet-wide L7 DPI protocol inventory, classification coverage, license-clean
              JA4/HASSH/OS fingerprint pivots, sensor vantage, and passive posture drift.
            </p>
          </div>
          <div class="flex flex-wrap items-center gap-2">
            <.ui_button navigate={~p"/security"} variant="ghost" size="sm">
              <.icon name="hero-shield-check" class="size-4" /> Security Overview
            </.ui_button>
            <.ui_button navigate={~p"/devices"} variant="outline" size="sm">
              <.icon name="hero-server-stack" class="size-4" /> Devices
            </.ui_button>
            <.ui_button
              :if={@can_read_profiles}
              navigate={~p"/settings/networks/visibility-profiles"}
              variant="outline"
              size="sm"
            >
              <.icon name="hero-adjustments-horizontal" class="size-4" /> Visibility Profiles
            </.ui_button>
          </div>
        </div>

        <div class="flex flex-wrap items-center justify-between gap-3">
          <.kpi_strip summary={@summary} loading={@loading} />
        </div>

        <div class="flex flex-wrap items-center justify-between gap-3 border-b border-sr-line pb-2">
          <nav
            id="visibility-tabs"
            class="flex flex-wrap gap-1"
            aria-label="Passive visibility views"
          >
            <.ui_button
              :for={{tab_id, label} <- @tabs}
              id={"visibility-tab-#{tab_id}"}
              patch={visibility_path(assigns, %{"tab" => tab_id, "offset" => 0, "search" => ""})}
              variant="ghost"
              size="sm"
              active={@tab == tab_id}
              aria-current={if @tab == tab_id, do: "page"}
            >
              {label}
            </.ui_button>
          </nav>

          <form
            id="visibility-time-form"
            phx-change="change_time"
            class="flex items-center gap-2"
          >
            <label for="visibility-time-select" class="text-xs text-sr-muted">Window</label>
            <select
              id="visibility-time-select"
              name="time"
              class={ui_field_class(size: "xs")}
            >
              <option :for={window <- @time_windows} value={window} selected={@time_window == window}>
                {time_window_label(window)}
              </option>
            </select>
          </form>
        </div>

        <.ui_alert :if={@load_error} id="visibility-load-error" variant="error">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <span>{@load_error}</span>
            <.ui_button
              id="visibility-retry-btn"
              type="button"
              phx-click="retry"
              variant="outline"
              size="xs"
            >
              Retry
            </.ui_button>
          </div>
        </.ui_alert>

        <div
          :if={@loading and is_nil(@tab_data)}
          id="visibility-loading"
          class="flex items-center justify-center gap-2 rounded-sr-surface border border-sr-line bg-sr-surface p-10 text-sm text-sr-muted"
        >
          <.ui_spinner size="sm" /> Loading passive visibility inventory...
        </div>

        <div :if={not is_nil(@tab_data) and is_nil(@load_error)}>
          <.protocols_tab
            :if={@tab == "protocols"}
            data={@tab_data}
            category={@category}
            search={@search}
            category_options={@category_options}
            timezone={@timezone}
            assigns_ctx={assigns}
          />
          <.classification_tab
            :if={@tab == "classification"}
            data={@tab_data}
          />
          <.fingerprints_tab
            :if={@tab == "fingerprints"}
            data={@tab_data}
            kind={@fingerprint_kind}
            search={@search}
            fingerprint_kinds={@fingerprint_kinds}
            timezone={@timezone}
            assigns_ctx={assigns}
          />
          <.sensors_tab
            :if={@tab == "sensors"}
            data={@tab_data}
            can_read_profiles={@can_read_profiles}
            can_write_profiles={@can_write_profiles}
            timezone={@timezone}
          />
          <.changes_tab
            :if={@tab == "changes"}
            data={@tab_data}
            timezone={@timezone}
          />
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr(:summary, :map, default: nil)
  attr(:loading, :boolean, default: true)

  defp kpi_strip(assigns) do
    ~H"""
    <div id="visibility-kpi-strip" class="grid w-full grid-cols-2 gap-3 sm:grid-cols-3 lg:grid-cols-6">
      <.kpi_card
        label="Active Devices"
        value={kpi_value(@summary, "total_devices", @loading)}
        href={~p"/devices"}
      />
      <.kpi_card
        label="Netprobe Observed"
        value={kpi_value(@summary, "observed_by_netprobe_count", @loading)}
        href={devices_srql_path("in:devices discovery_sources:(passive-netprobe)")}
      />
      <.kpi_card
        label="Classified"
        value={kpi_value(@summary, "classified_count", @loading)}
        href={devices_srql_path("in:devices unclassified:false")}
        tone="success"
      />
      <.kpi_card
        label="Unclassified"
        value={kpi_value(@summary, "unclassified_count", @loading)}
        href={devices_srql_path("in:devices unclassified:true")}
        tone="warning"
      />
      <.kpi_card
        label="L7 Protocols"
        value={kpi_value(@summary, "unique_protocol_count", @loading)}
        tone="info"
      />
      <.kpi_card
        label="Active Sensors"
        value={kpi_value(@summary, "active_sensor_count", @loading)}
      />
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)
  attr(:href, :string, default: nil)
  attr(:tone, :string, default: "base")

  defp kpi_card(assigns) do
    ~H"""
    <div class="rounded-sr-control border border-sr-line bg-sr-surface p-3.5">
      <div class="text-[11px] font-semibold uppercase tracking-wider text-sr-muted">
        {@label}
      </div>
      <%= if @href do %>
        <.link
          navigate={@href}
          class={[
            "mt-1 block text-2xl font-semibold tabular-nums hover:underline",
            kpi_tone_class(@tone)
          ]}
        >
          {@value}
        </.link>
      <% else %>
        <div class={["mt-1 text-2xl font-semibold tabular-nums", kpi_tone_class(@tone)]}>
          {@value}
        </div>
      <% end %>
    </div>
    """
  end

  attr(:data, :map, required: true)
  attr(:category, :string, default: "")
  attr(:search, :string, default: "")
  attr(:category_options, :list, required: true)
  attr(:timezone, :string, required: true)
  attr(:assigns_ctx, :map, required: true)

  defp protocols_tab(assigns) do
    items = Map.get(assigns.data, "items", [])
    pagination = Map.get(assigns.data, "pagination", %{})
    assigns = assigns |> assign(:items, items) |> assign(:pagination, pagination)

    ~H"""
    <.ui_panel id="visibility-protocols-panel">
      <:header>
        <div class="flex w-full flex-wrap items-center justify-between gap-3">
          <div>
            <h2 class="text-sm font-semibold text-sr-ink">Observed L7 Protocols</h2>
            <p class="text-xs text-sr-muted">
              Protocol metadata only; payloads, URIs, and raw DNS query names are never stored.
            </p>
          </div>
          <form
            id="visibility-protocol-filter-form"
            phx-change="filter_protocols"
            phx-submit="filter_protocols"
            class="flex flex-wrap items-center gap-2"
          >
            <select
              name="category"
              aria-label="Protocol category"
              class={ui_field_class(size: "xs")}
            >
              <option
                :for={{val, label} <- @category_options}
                value={val}
                selected={@category == val}
              >
                {label}
              </option>
            </select>
            <.ui_input
              name="search"
              value={@search}
              placeholder="Filter protocol..."
              size="xs"
              phx-debounce="250"
            />
          </form>
        </div>
      </:header>

      <div
        :if={@items == []}
        id="visibility-protocols-empty"
        class="p-8 text-center text-sm text-sr-muted"
      >
        No L7 DPI protocols observed in this time window.
      </div>

      <div :if={@items != []} class="sr-ui-table-shell">
        <table
          id="visibility-protocols-table"
          class={ui_table_class(size: "sm", zebra: true, class: "w-full")}
        >
          <thead>
            <tr class="text-xs uppercase tracking-wide text-sr-muted">
              <th>Protocol</th>
              <th>Category</th>
              <th>Sensitivity</th>
              <th class="text-right">Devices</th>
              <th class="text-right">Observations</th>
              <th class="text-right">Avg Confidence</th>
              <th>Last Observed</th>
              <th class="text-right">Pivot</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @items}>
              <% proto_key = row["protocol"] || "" %>
              <% entry = DpiProtocolCatalog.lookup(proto_key) %>
              <% category = row["category"] || entry.category %>
              <% sensitivity = row["sensitivity"] || entry.sensitivity %>
              <% drilldown = row["drilldown_query"] || "in:devices dpi_protocol:#{proto_key}" %>
              <td>
                <.link
                  navigate={devices_srql_path(drilldown)}
                  class="font-medium text-sr-brand hover:underline"
                >
                  {row["label"] || entry.label}
                </.link>
                <div class="font-mono text-[11px] text-sr-muted">{proto_key}</div>
              </td>
              <td>
                <.ui_badge size="xs" variant={category_badge_variant(category)}>
                  {category_label(category)}
                </.ui_badge>
              </td>
              <td>
                <.ui_badge size="xs" variant={sensitivity_badge_variant(sensitivity)}>
                  {sensitivity}
                </.ui_badge>
              </td>
              <td class="text-right font-mono text-xs tabular-nums">{row["device_count"] || 0}</td>
              <td class="text-right font-mono text-xs tabular-nums">
                {row["observation_count"] || 0}
              </td>
              <td class="text-right font-mono text-xs tabular-nums">
                {format_confidence(row["avg_confidence"])}
              </td>
              <td class="font-mono text-xs">
                <.user_time
                  id={"visibility-proto-time-#{dom_key(proto_key)}"}
                  value={row["last_observed_at"]}
                  timezone={@timezone}
                  style={:compact}
                  fallback="-"
                />
              </td>
              <td class="text-right">
                <.ui_button
                  navigate={devices_srql_path(drilldown)}
                  size="xs"
                  variant="ghost"
                >
                  Devices <.icon name="hero-arrow-right" class="size-3" />
                </.ui_button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.pagination_bar
        pagination={@pagination}
        assigns_ctx={@assigns_ctx}
        id="visibility-protocols-pagination"
      />
    </.ui_panel>
    """
  end

  attr(:data, :map, required: true)

  defp classification_tab(assigns) do
    tiers = Map.get(assigns.data, "confidence_tiers", %{})
    families = Map.get(assigns.data, "evidence_families", [])
    sources = Map.get(assigns.data, "sources", [])

    assigns =
      assigns
      |> assign(:tiers, tiers)
      |> assign(:families, families)
      |> assign(:sources, sources)

    ~H"""
    <div id="visibility-classification-panel" class="space-y-4">
      <.ui_panel>
        <:header>
          <div class="flex w-full flex-wrap items-center justify-between gap-2">
            <div>
              <h2 class="text-sm font-semibold text-sr-ink">Classification Coverage</h2>
              <p class="text-xs text-sr-muted">
                Classified: {Map.get(@data, "classified_count", 0)} &middot;
                Unclassified: {Map.get(@data, "unclassified_count", 0)}
              </p>
            </div>
            <.ui_badge :if={@data["rule_pack_version"]} size="xs" variant="ghost">
              Rule Pack {@data["rule_pack_version"]}
            </.ui_badge>
          </div>
        </:header>

        <div class="grid grid-cols-2 gap-3 sm:grid-cols-4">
          <.tier_card label="High (>= 85%)" count={Map.get(@tiers, "high", 0)} variant="success" />
          <.tier_card label="Medium (60-84%)" count={Map.get(@tiers, "medium", 0)} variant="info" />
          <.tier_card label="Low (1-59%)" count={Map.get(@tiers, "low", 0)} variant="warning" />
          <.tier_card
            label="Unclassified"
            count={Map.get(@tiers, "none", 0)}
            variant="ghost"
            href={devices_srql_path("in:devices unclassified:true")}
          />
        </div>
      </.ui_panel>

      <div class="grid grid-cols-1 gap-4 lg:grid-cols-2">
        <.ui_panel id="visibility-evidence-families-panel">
          <:header>
            <div>
              <h3 class="text-sm font-semibold text-sr-ink">Evidence Families</h3>
              <p class="text-xs text-sr-muted">
                Winning passive evidence family ordered by authority
              </p>
            </div>
          </:header>

          <div class="sr-ui-table-shell">
            <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
              <thead>
                <tr class="text-xs uppercase tracking-wide text-sr-muted">
                  <th>Family</th>
                  <th class="text-right">Devices</th>
                  <th class="text-right">Pivot</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={entry <- @families}>
                  <td class="font-mono text-xs text-sr-ink">{entry["family"]}</td>
                  <td class="text-right font-mono text-xs tabular-nums">
                    {entry["device_count"] || 0}
                  </td>
                  <td class="text-right">
                    <.ui_button
                      :if={present?(entry["drilldown_query"])}
                      navigate={devices_srql_path(entry["drilldown_query"])}
                      size="xs"
                      variant="ghost"
                    >
                      Devices
                    </.ui_button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </.ui_panel>

        <.ui_panel id="visibility-sources-panel">
          <:header>
            <div>
              <h3 class="text-sm font-semibold text-sr-ink">Classification Sources</h3>
              <p class="text-xs text-sr-muted">
                Breakdown by authoritative `classification_source`
              </p>
            </div>
          </:header>

          <div :if={@sources == []} class="p-6 text-center text-sm text-sr-muted">
            No classification source data in this time window.
          </div>

          <div :if={@sources != []} class="sr-ui-table-shell">
            <table class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
              <thead>
                <tr class="text-xs uppercase tracking-wide text-sr-muted">
                  <th>Source</th>
                  <th class="text-right">Devices</th>
                  <th class="text-right">Pivot</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={entry <- @sources}>
                  <td class="font-mono text-xs text-sr-ink">{entry["source"]}</td>
                  <td class="text-right font-mono text-xs tabular-nums">
                    {entry["device_count"] || 0}
                  </td>
                  <td class="text-right">
                    <.ui_button
                      :if={present?(entry["drilldown_query"])}
                      navigate={devices_srql_path(entry["drilldown_query"])}
                      size="xs"
                      variant="ghost"
                    >
                      Devices
                    </.ui_button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </.ui_panel>
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:count, :integer, default: 0)
  attr(:variant, :string, default: "ghost")
  attr(:href, :string, default: nil)

  defp tier_card(assigns) do
    ~H"""
    <div class="rounded-sr-control border border-sr-line bg-sr-subtle/30 p-3">
      <div class="flex items-center justify-between gap-2">
        <span class="text-xs text-sr-muted">{@label}</span>
        <.ui_badge size="xs" variant={@variant}>{@count}</.ui_badge>
      </div>
      <%= if @href do %>
        <.link navigate={@href} class="mt-2 inline-block text-xs text-sr-brand hover:underline">
          View devices
        </.link>
      <% end %>
    </div>
    """
  end

  attr(:data, :map, required: true)
  attr(:kind, :string, default: "ja4")
  attr(:search, :string, default: "")
  attr(:fingerprint_kinds, :list, required: true)
  attr(:timezone, :string, required: true)
  attr(:assigns_ctx, :map, required: true)

  defp fingerprints_tab(assigns) do
    items = Map.get(assigns.data, "items", [])
    pagination = Map.get(assigns.data, "pagination", %{})
    assigns = assigns |> assign(:items, items) |> assign(:pagination, pagination)

    ~H"""
    <.ui_panel id="visibility-fingerprints-panel">
      <:header>
        <div class="flex w-full flex-wrap items-center justify-between gap-3">
          <div>
            <h2 class="text-sm font-semibold text-sr-ink">Fingerprint Pivot</h2>
            <p class="text-xs text-sr-muted">
              License-clean JA4 (BSD-3), HASSH (BSD-3), and passive OS families. JA4S is read-if-present only.
            </p>
          </div>
          <form
            id="visibility-fingerprint-filter-form"
            phx-change="filter_fingerprints"
            phx-submit="filter_fingerprints"
            class="flex flex-wrap items-center gap-2"
          >
            <select
              name="kind"
              aria-label="Fingerprint kind"
              class={ui_field_class(size: "xs")}
            >
              <option
                :for={{val, label} <- @fingerprint_kinds}
                value={val}
                selected={@kind == val}
              >
                {label}
              </option>
            </select>
            <.ui_input
              name="search"
              value={@search}
              placeholder="Filter fingerprint..."
              size="xs"
              phx-debounce="250"
            />
          </form>
        </div>
      </:header>

      <div
        :if={@items == []}
        id="visibility-fingerprints-empty"
        class="p-8 text-center text-sm text-sr-muted"
      >
        No {@kind} fingerprints recorded in this time window.
      </div>

      <div :if={@items != []} class="sr-ui-table-shell">
        <table
          id="visibility-fingerprints-table"
          class={ui_table_class(size: "sm", zebra: true, class: "w-full")}
        >
          <thead>
            <tr class="text-xs uppercase tracking-wide text-sr-muted">
              <th>Fingerprint</th>
              <th>OS Family</th>
              <th class="text-right">Devices</th>
              <th class="text-right">Sensors</th>
              <th>Last Observed</th>
              <th class="text-right">Pivot</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{row, idx} <- Enum.with_index(@items)}>
              <% value = row["value"] || "" %>
              <% drilldown = row["drilldown_query"] || "in:devices #{@kind}:#{value}" %>
              <td class="max-w-[26rem] truncate font-mono text-xs text-sr-ink" title={value}>
                <.link navigate={devices_srql_path(drilldown)} class="text-sr-brand hover:underline">
                  {value}
                </.link>
              </td>
              <td class="text-xs text-sr-muted">{row["os_family"] || "-"}</td>
              <td class="text-right font-mono text-xs tabular-nums">{row["device_count"] || 0}</td>
              <td class="text-right font-mono text-xs tabular-nums">{row["sensor_count"] || 0}</td>
              <td class="font-mono text-xs">
                <.user_time
                  id={"visibility-fp-time-#{idx}"}
                  value={row["last_observed_at"]}
                  timezone={@timezone}
                  style={:compact}
                  fallback="-"
                />
              </td>
              <td class="text-right">
                <.ui_button navigate={devices_srql_path(drilldown)} size="xs" variant="ghost">
                  Devices <.icon name="hero-arrow-right" class="size-3" />
                </.ui_button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <.pagination_bar
        pagination={@pagination}
        assigns_ctx={@assigns_ctx}
        id="visibility-fingerprints-pagination"
      />
    </.ui_panel>
    """
  end

  attr(:data, :map, required: true)
  attr(:can_read_profiles, :boolean, default: false)
  attr(:can_write_profiles, :boolean, default: false)
  attr(:timezone, :string, required: true)

  defp sensors_tab(assigns) do
    items = Map.get(assigns.data, "items", [])
    guidance = Map.get(assigns.data, "guidance", PassiveVisibility.deployment_guidance())
    assigns = assigns |> assign(:items, items) |> assign(:guidance, guidance)

    ~H"""
    <div id="visibility-sensors-panel" class="space-y-4">
      <.ui_panel>
        <:header>
          <div class="flex w-full flex-wrap items-center justify-between gap-3">
            <div>
              <h2 class="text-sm font-semibold text-sr-ink">Sensor Vantage Coverage</h2>
              <p class="text-xs text-sr-muted">
                Active netprobe sensors, allowlisted capture interfaces, and vantage modes
              </p>
            </div>
            <.ui_button
              :if={@can_read_profiles}
              navigate={~p"/settings/networks/visibility-profiles"}
              size="xs"
              variant="outline"
            >
              Configure Visibility Profiles
            </.ui_button>
          </div>
        </:header>

        <div
          :if={@items == []}
          id="visibility-sensors-empty"
          class="space-y-3 rounded-sr-control border border-dashed border-sr-line bg-sr-subtle/30 p-8 text-center"
        >
          <.icon name="hero-signal-slash" class="mx-auto size-8 text-sr-muted" />
          <div class="text-sm font-semibold text-sr-ink">
            No active netprobe sensors reporting in this partition
          </div>
          <p class="mx-auto max-w-xl text-xs leading-relaxed text-sr-muted">
            Assign the netprobe add-on and configure a Visibility Profile with explicit capture
            interfaces (such as a Proxmox/KVM bridge like <code class="font-mono">vmbr0</code>
            or a dedicated switch SPAN/mirror NIC like <code class="font-mono">ens18</code>).
          </p>
          <div class="flex justify-center gap-2 pt-1">
            <.ui_button
              :if={@can_read_profiles}
              navigate={~p"/settings/networks/visibility-profiles"}
              size="sm"
              variant="primary"
            >
              Open Visibility Profiles
            </.ui_button>
          </div>
        </div>

        <div :if={@items != []} class="sr-ui-table-shell">
          <table
            id="visibility-sensors-table"
            class={ui_table_class(size: "sm", zebra: true, class: "w-full")}
          >
            <thead>
              <tr class="text-xs uppercase tracking-wide text-sr-muted">
                <th>Agent</th>
                <th>Capture Mode</th>
                <th>Interfaces</th>
                <th :if={@can_read_profiles}>Profiles</th>
                <th class="text-right">Devices</th>
                <th class="text-right">Protocols</th>
                <th>Last Report</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={{sensor, idx} <- Enum.with_index(@items)}>
                <td>
                  <div class="font-medium text-sr-ink">
                    {sensor["agent_name"] || sensor["agent_id"]}
                  </div>
                  <div class="font-mono text-[11px] text-sr-muted">{sensor["agent_id"]}</div>
                </td>
                <td>
                  <.ui_badge
                    :if={present?(sensor["capture_mode"])}
                    size="xs"
                    variant={capture_mode_variant(sensor["capture_mode"])}
                  >
                    {capture_mode_label(sensor["capture_mode"])}
                  </.ui_badge>
                  <span :if={not present?(sensor["capture_mode"])} class="text-xs text-sr-muted">
                    unspecified
                  </span>
                </td>
                <td>
                  <div class="flex flex-wrap gap-1">
                    <.ui_badge
                      :for={iface <- List.wrap(sensor["capture_interfaces"])}
                      size="xs"
                      variant={if iface["kind"] == "bridge", do: "info", else: "ghost"}
                    >
                      {iface["name"]} ({iface["kind"] || "other"})
                    </.ui_badge>
                    <span
                      :if={List.wrap(sensor["capture_interfaces"]) == []}
                      class="text-xs text-sr-muted"
                    >
                      none
                    </span>
                  </div>
                </td>
                <td :if={@can_read_profiles}>
                  <div class="flex flex-wrap gap-1">
                    <.ui_badge
                      :for={profile <- List.wrap(sensor["profiles"])}
                      size="xs"
                      variant="outline"
                    >
                      {profile["name"]}
                    </.ui_badge>
                    <span :if={List.wrap(sensor["profiles"]) == []} class="text-xs text-sr-muted">
                      none
                    </span>
                  </div>
                </td>
                <td class="text-right font-mono text-xs tabular-nums">
                  {sensor["observed_device_count"] || 0}
                </td>
                <td class="text-right font-mono text-xs tabular-nums">
                  {sensor["observed_protocol_count"] || 0}
                </td>
                <td class="font-mono text-xs">
                  <.user_time
                    id={"visibility-sensor-time-#{idx}"}
                    value={sensor["last_report_at"]}
                    timezone={@timezone}
                    style={:compact}
                    fallback="-"
                  />
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </.ui_panel>

      <div id="visibility-deployment-guidance" class="grid grid-cols-1 gap-3 md:grid-cols-3">
        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4">
          <div class="text-xs font-semibold uppercase tracking-wide text-sr-brand">
            Hypervisor Bridge (Recommended)
          </div>
          <p class="mt-1.5 text-xs leading-relaxed text-sr-muted">
            {@guidance["hypervisor_bridge"]}
          </p>
        </div>
        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4">
          <div class="text-xs font-semibold uppercase tracking-wide text-sr-ink">
            Switch SPAN / Mirror
          </div>
          <p class="mt-1.5 text-xs leading-relaxed text-sr-muted">
            {@guidance["span_mirror"]}
          </p>
        </div>
        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4">
          <div class="text-xs font-semibold uppercase tracking-wide text-sr-ink">
            Broadcast Domain Scope
          </div>
          <p class="mt-1.5 text-xs leading-relaxed text-sr-muted">
            {@guidance["broadcast_domain"]}
          </p>
        </div>
      </div>
    </div>
    """
  end

  attr(:data, :map, required: true)
  attr(:timezone, :string, required: true)

  defp changes_tab(assigns) do
    items = Map.get(assigns.data, "items", [])
    assigns = assign(assigns, :items, items)

    ~H"""
    <.ui_panel id="visibility-changes-panel">
      <:header>
        <div>
          <h2 class="text-sm font-semibold text-sr-ink">Recent Passive Changes</h2>
          <p class="text-xs text-sr-muted">
            New protocol, fingerprint drift, and unexpected OT/management events emitted to JetStream
          </p>
        </div>
      </:header>

      <div
        :if={@items == []}
        id="visibility-changes-empty"
        class="p-8 text-center text-sm text-sr-muted"
      >
        No passive posture drift events recorded in this time window.
      </div>

      <div :if={@items != []} class="sr-ui-table-shell">
        <table
          id="visibility-changes-table"
          class={ui_table_class(size: "sm", zebra: true, class: "w-full")}
        >
          <thead>
            <tr class="text-xs uppercase tracking-wide text-sr-muted">
              <th>Severity</th>
              <th>Event</th>
              <th>Device</th>
              <th>Detail</th>
              <th>Time</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={{event, idx} <- Enum.with_index(@items)}>
              <td>
                <.ui_badge size="xs" variant={badge_variant_for(event["severity"])}>
                  {event["severity"] || "Info"}
                </.ui_badge>
              </td>
              <td>
                <div class="font-mono text-xs text-sr-ink">{event["event_code"] || "-"}</div>
                <div :if={present?(event["message"])} class="text-xs text-sr-muted">
                  {event["message"]}
                </div>
              </td>
              <td>
                <%= if present?(event["device_uid"]) do %>
                  <.link
                    navigate={~p"/devices/#{event["device_uid"]}"}
                    class="font-mono text-xs text-sr-brand hover:underline"
                  >
                    {event["device_ip"] || event["device_uid"]}
                  </.link>
                <% else %>
                  <span class="font-mono text-xs text-sr-muted">{event["device_ip"] || "-"}</span>
                <% end %>
              </td>
              <td class="text-xs text-sr-muted">
                {format_passive_change(event["passive_change"])}
              </td>
              <td class="font-mono text-xs">
                <.user_time
                  id={"visibility-change-time-#{idx}"}
                  value={event["time"]}
                  timezone={@timezone}
                  style={:compact}
                  fallback="-"
                />
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </.ui_panel>
    """
  end

  attr(:pagination, :map, default: %{})
  attr(:assigns_ctx, :map, required: true)
  attr(:id, :string, required: true)

  defp pagination_bar(assigns) do
    offset = Map.get(assigns.pagination, "offset", 0) || 0
    limit = Map.get(assigns.pagination, "limit", @default_limit) || @default_limit
    total = Map.get(assigns.pagination, "total", 0) || 0
    has_more = Map.get(assigns.pagination, "has_more", false) == true

    assigns =
      assigns
      |> assign(:offset, offset)
      |> assign(:limit, limit)
      |> assign(:total, total)
      |> assign(:has_more, has_more)

    ~H"""
    <div
      :if={@offset > 0 or @has_more}
      id={@id}
      class="mt-4 flex items-center justify-between gap-2 border-t border-sr-line pt-3 text-xs text-sr-muted"
    >
      <span>Offset {@offset} &middot; Total {@total}</span>
      <div class="flex items-center gap-2">
        <.ui_button
          :if={@offset > 0}
          patch={visibility_path(@assigns_ctx, %{"offset" => max(0, @offset - @limit)})}
          size="xs"
          variant="outline"
        >
          Previous
        </.ui_button>
        <.ui_button
          :if={@has_more}
          patch={visibility_path(@assigns_ctx, %{"offset" => @offset + @limit})}
          size="xs"
          variant="outline"
        >
          Next
        </.ui_button>
      </div>
    </div>
    """
  end

  defp format_passive_change(%{} = change) when map_size(change) > 0 do
    prev = change["previous_value"]
    next = change["new_value"] || change["protocol"]
    iface = change["interface"]

    parts =
      Enum.reject(
        [
          if(present?(prev) and present?(next), do: "#{prev} -> #{next}"),
          if(not present?(prev) and present?(next), do: "#{next}"),
          if(present?(change["category"]), do: "(#{change["category"]})"),
          if(present?(iface), do: "via #{iface}")
        ],
        &is_nil/1
      )

    case parts do
      [] -> "-"
      list -> Enum.join(list, " ")
    end
  end

  defp format_passive_change(_), do: "-"

  defp visibility_path(assigns, overrides) do
    params =
      %{
        "tab" => Map.get(overrides, "tab", assigns.tab),
        "time" => Map.get(overrides, "time", assigns.time_window),
        "partition" => Map.get(overrides, "partition", assigns.partition),
        "category" => Map.get(overrides, "category", assigns.category),
        "search" => Map.get(overrides, "search", assigns.search),
        "kind" => Map.get(overrides, "kind", assigns.fingerprint_kind),
        "offset" => Map.get(overrides, "offset", assigns.offset)
      }
      |> Enum.reject(fn {k, v} ->
        v in [nil, ""] or
          (k == "offset" and v == 0) or
          (k == "kind" and Map.get(overrides, "tab", assigns.tab) != "fingerprints") or
          (k == "category" and Map.get(overrides, "tab", assigns.tab) != "protocols")
      end)
      |> Map.new()

    ~p"/security/visibility?#{params}"
  end

  defp devices_srql_path(query), do: ~p"/devices?#{%{q: query}}"

  defp kpi_value(nil, _key, true), do: "..."
  defp kpi_value(nil, _key, false), do: "0"
  defp kpi_value(summary, key, _loading), do: summary |> Map.get(key, 0) |> to_string()

  defp kpi_tone_class("success"), do: "text-success"
  defp kpi_tone_class("warning"), do: "text-warning"
  defp kpi_tone_class("info"), do: "text-info"
  defp kpi_tone_class(_), do: "text-sr-ink"

  defp category_badge_variant("ot_ics"), do: "error"
  defp category_badge_variant("management"), do: "warning"
  defp category_badge_variant("iot_media"), do: "info"
  defp category_badge_variant("discovery"), do: "outline"
  defp category_badge_variant(_), do: "ghost"

  defp category_label("ot_ics"), do: "OT / ICS"
  defp category_label("iot_media"), do: "IoT / Media"
  defp category_label("management"), do: "Management"
  defp category_label("discovery"), do: "Discovery"
  defp category_label("it"), do: "IT"
  defp category_label(_), do: "Other"

  defp sensitivity_badge_variant("critical"), do: "error"
  defp sensitivity_badge_variant("elevated"), do: "warning"
  defp sensitivity_badge_variant(_), do: "ghost"

  defp capture_mode_variant("hypervisor_bridge"), do: "info"
  defp capture_mode_variant("span_mirror"), do: "outline"
  defp capture_mode_variant(_), do: "ghost"

  defp capture_mode_label("hypervisor_bridge"), do: "Hypervisor Bridge"
  defp capture_mode_label("span_mirror"), do: "SPAN / Mirror"
  defp capture_mode_label("host_local"), do: "Host Local"
  defp capture_mode_label(other), do: other

  defp time_window_label("1h"), do: "Last 1h"
  defp time_window_label("6h"), do: "Last 6h"
  defp time_window_label("24h"), do: "Last 24h"
  defp time_window_label("7d"), do: "Last 7d"
  defp time_window_label("30d"), do: "Last 30d"
  defp time_window_label("all"), do: "All time"
  defp time_window_label(other), do: other

  defp format_confidence(nil), do: "-"
  defp format_confidence(val) when is_float(val), do: "#{round(val * 100)}%"
  defp format_confidence(val) when is_integer(val), do: "#{val}%"
  defp format_confidence(_), do: "-"

  defp normalize_tab(tab) when tab in @valid_tabs, do: tab
  defp normalize_tab(_), do: "protocols"

  defp normalize_kind(kind) when kind in @valid_kinds, do: kind
  defp normalize_kind(_), do: "ja4"

  defp normalize_time(time) when time in @time_windows, do: time
  defp normalize_time(_), do: "7d"

  defp parse_offset(val) when is_integer(val) and val >= 0, do: val

  defp parse_offset(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {parsed, ""} when parsed >= 0 -> parsed
      _ -> 0
    end
  end

  defp parse_offset(_), do: 0

  defp clean_param(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp clean_param(_), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: value

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_), do: true

  defp dom_key(value) do
    value
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
    |> String.trim("-")
  end

  defp default_partition(%{partition: partition}) when is_binary(partition) and partition != "", do: partition

  defp default_partition(_), do: "default"

  defp user_timezone(%{user: %{timezone: tz}}) when is_binary(tz) and tz != "", do: tz
  defp user_timezone(_), do: "Etc/UTC"

  defp format_error({:invalid, msg}) when is_binary(msg), do: msg
  defp format_error(_), do: "Failed to load passive visibility inventory."

  defp service do
    Application.get_env(
      :serviceradar_web_ng,
      :passive_visibility_service,
      PassiveVisibility
    )
  end
end
