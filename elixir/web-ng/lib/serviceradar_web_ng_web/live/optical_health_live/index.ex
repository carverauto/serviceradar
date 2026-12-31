defmodule ServiceRadarWebNGWeb.OpticalHealthLive.Index do
  @moduledoc """
  Fleet Optical Health Triage LiveView (`/optical-health`).

  Provides Observium-parity optical transceiver triage (`Triage`, `List`,
  `Fleet Map` tabs), summary chips for mutually exclusive `health` states
  (`alert`, `warning`, `no_readings`, `ok`) plus independent directional `<3 dB`
  margin flags (`RX low`, `RX high`, `TX low`, `TX high`), `-30..+10 dBm` TX/RX
  margin bars, 24h RX sparklines, and a multi-month attenuation trend drilldown.
  """

  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.OpticalHealthLive.Components

  alias ServiceRadarWebNG.Devices.OpticalAndHardware

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]

    socket =
      socket
      |> assign(:page_title, "Optical Health")
      |> assign(:active_tab, "triage")
      |> assign(:filters, %{
        "device_uid" => "",
        "vendor" => "",
        "part_number" => "",
        "serial_number" => "",
        "form_factor" => "",
        "health" => "",
        "margin_flag" => ""
      })
      |> assign(:selected_optic, nil)
      |> assign(:srql, %{
        enabled: true,
        entity: "transceivers",
        page_path: "/optical-health",
        query: "in:transceivers sort:rx_margin_db:asc"
      })
      |> assign(:summary, %{
        total: 0,
        alert: 0,
        warning: 0,
        no_readings: 0,
        ok: 0,
        rx_low_margin: 0,
        rx_high_margin: 0,
        tx_low_margin: 0,
        tx_high_margin: 0
      })
      |> assign(:item_count, 0)
      |> assign(:group_counts, %{alert: 0, warning: 0, no_readings: 0, ok: 0})
      |> assign(:fleet_devices, [])
      |> assign(:error, nil)
      |> stream(:transceivers, [], reset: true)
      |> stream(:alert_transceivers, [], reset: true)
      |> stream(:warning_transceivers, [], reset: true)
      |> stream(:no_readings_transceivers, [], reset: true)
      |> stream(:ok_transceivers, [], reset: true)

    socket =
      if connected?(socket) do
        load_data(socket, scope)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket)
      when tab in ["triage", "list", "fleet_map"] do
    {:noreply, assign(socket, :active_tab, tab)}
  end

  def handle_event("filter_change", params, socket) do
    filters =
      socket.assigns.filters
      |> Map.put("device_uid", Map.get(params, "device_uid", ""))
      |> Map.put("vendor", Map.get(params, "vendor", ""))
      |> Map.put("part_number", Map.get(params, "part_number", ""))
      |> Map.put("serial_number", Map.get(params, "serial_number", ""))
      |> Map.put("form_factor", Map.get(params, "form_factor", ""))

    {:noreply,
     socket
     |> assign(:filters, filters)
     |> load_data(socket.assigns[:current_scope])}
  end

  def handle_event("toggle_chip", %{"kind" => "health", "value" => val}, socket) do
    next = if socket.assigns.filters["health"] == val, do: "", else: val
    filters = Map.put(socket.assigns.filters, "health", next)

    {:noreply,
     socket
     |> assign(:filters, filters)
     |> load_data(socket.assigns[:current_scope])}
  end

  def handle_event("toggle_chip", %{"kind" => "margin", "value" => val}, socket) do
    next = if socket.assigns.filters["margin_flag"] == val, do: "", else: val
    filters = Map.put(socket.assigns.filters, "margin_flag", next)

    {:noreply,
     socket
     |> assign(:filters, filters)
     |> load_data(socket.assigns[:current_scope])}
  end

  def handle_event("select_optic", %{"id" => id}, socket) do
    scope = socket.assigns[:current_scope]

    case OpticalAndHardware.get_transceiver(scope, id) do
      {:ok, optic} -> {:noreply, assign(socket, :selected_optic, optic)}
      {:error, _} -> {:noreply, assign(socket, :selected_optic, nil)}
    end
  end

  def handle_event("close_drilldown", _params, socket) do
    {:noreply, assign(socket, :selected_optic, nil)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div id="optical-health-page" class="mx-auto max-w-7xl space-y-6 p-6">
        <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
          <div>
            <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">Optical Health</h1>
            <p class="text-sm text-sr-muted">
              Fleet DOM triage, directional &lt;3 dB margin flags, and transceiver attenuation trends.
            </p>
          </div>
          <div class="inline-flex rounded-sr-control border border-sr-line bg-sr-surface p-1 text-xs">
            <button
              :for={
                {id, label} <- [{"triage", "Triage"}, {"list", "List"}, {"fleet_map", "Fleet Map"}]
              }
              id={"optical-tab-#{id}"}
              type="button"
              phx-click="switch_tab"
              phx-value-tab={id}
              class={[
                "rounded px-3 py-1.5 font-medium transition-colors",
                if(@active_tab == id,
                  do: "bg-sr-brand text-white",
                  else: "text-sr-muted hover:text-sr-ink"
                )
              ]}
            >
              {label}
            </button>
          </div>
        </div>

        <div id="optical-summary-chips" class="flex flex-wrap gap-2">
          <button
            id="optical-health-chip-alert"
            type="button"
            phx-click="toggle_chip"
            phx-value-kind="health"
            phx-value-value="alert"
            class={chip_class(@filters["health"] == "alert", :rose)}
          >
            Alert <span class="ml-1 font-mono">{@summary.alert}</span>
          </button>
          <button
            id="optical-health-chip-warning"
            type="button"
            phx-click="toggle_chip"
            phx-value-kind="health"
            phx-value-value="warning"
            class={chip_class(@filters["health"] == "warning", :amber)}
          >
            Warning <span class="ml-1 font-mono">{@summary.warning}</span>
          </button>
          <button
            id="optical-health-chip-no_readings"
            type="button"
            phx-click="toggle_chip"
            phx-value-kind="health"
            phx-value-value="no_readings"
            class={chip_class(@filters["health"] == "no_readings", :neutral)}
          >
            No readings <span class="ml-1 font-mono">{@summary.no_readings}</span>
          </button>
          <button
            id="optical-health-chip-ok"
            type="button"
            phx-click="toggle_chip"
            phx-value-kind="health"
            phx-value-value="ok"
            class={chip_class(@filters["health"] == "ok", :emerald)}
          >
            OK <span class="ml-1 font-mono">{@summary.ok}</span>
          </button>

          <span class="mx-1 self-center text-sr-line">|</span>

          <button
            :for={
              {flag, label, count} <- [
                {"rx_low", "<3 dB RX low", @summary.rx_low_margin},
                {"rx_high", "<3 dB RX high", @summary.rx_high_margin},
                {"tx_low", "<3 dB TX low", @summary.tx_low_margin},
                {"tx_high", "<3 dB TX high", @summary.tx_high_margin}
              ]
            }
            id={"optical-margin-chip-#{flag}"}
            type="button"
            phx-click="toggle_chip"
            phx-value-kind="margin"
            phx-value-value={flag}
            class={chip_class(@filters["margin_flag"] == flag, :amber)}
          >
            {label} <span class="ml-1 font-mono">{count}</span>
          </button>
        </div>

        <form
          id="optical-filters-form"
          phx-change="filter_change"
          class="grid grid-cols-2 gap-3 rounded-sr-panel border border-sr-line bg-sr-surface p-4 md:grid-cols-3 lg:grid-cols-5"
        >
          <input
            type="text"
            name="device_uid"
            value={@filters["device_uid"]}
            placeholder="Device UID"
            class="rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1.5 text-xs text-sr-ink placeholder:text-sr-muted"
          />
          <input
            type="text"
            name="vendor"
            value={@filters["vendor"]}
            placeholder="Vendor"
            class="rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1.5 text-xs text-sr-ink placeholder:text-sr-muted"
          />
          <input
            type="text"
            name="part_number"
            value={@filters["part_number"]}
            placeholder="Part number"
            class="rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1.5 text-xs text-sr-ink placeholder:text-sr-muted"
          />
          <input
            type="text"
            name="serial_number"
            value={@filters["serial_number"]}
            placeholder="Serial number"
            class="rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1.5 text-xs text-sr-ink placeholder:text-sr-muted"
          />
          <input
            type="text"
            name="form_factor"
            value={@filters["form_factor"]}
            placeholder="Form factor (QSFP28)"
            class="rounded-sr-control border border-sr-line bg-sr-canvas px-2.5 py-1.5 text-xs text-sr-ink placeholder:text-sr-muted"
          />
        </form>

        <div
          :if={@error}
          class="rounded-sr-panel border border-rose-500/40 bg-rose-500/10 p-4 text-sm text-rose-300"
        >
          {@error}
        </div>

        <%= cond do %>
          <% @active_tab == "triage" -> %>
            <div id="optical-triage-groups" class="space-y-4">
              <div
                :for={
                  {group_key, title, stream_items, count} <- [
                    {:alert, "Alert", @streams.alert_transceivers, @group_counts.alert},
                    {:warning, "Warning", @streams.warning_transceivers, @group_counts.warning},
                    {:no_readings, "No readings", @streams.no_readings_transceivers,
                     @group_counts.no_readings},
                    {:ok, "OK", @streams.ok_transceivers, @group_counts.ok}
                  ]
                }
                :if={count > 0}
                id={"optical-group-#{group_key}"}
                class="rounded-sr-panel border border-sr-line bg-sr-surface overflow-hidden"
              >
                <div class="flex items-center justify-between border-b border-sr-line bg-sr-subtle/40 px-4 py-2.5">
                  <span class="text-sm font-semibold text-sr-ink">{title}</span>
                  <span class="font-mono text-xs text-sr-muted">{count}</span>
                </div>
                <.optic_table stream_id={"optical-group-rows-#{group_key}"} rows={stream_items} />
              </div>
              <div
                :if={@item_count == 0}
                class="rounded-sr-panel border border-sr-line bg-sr-surface p-8 text-center text-sm text-sr-muted"
              >
                No optical transceivers match the current filters.
              </div>
            </div>
          <% @active_tab == "list" -> %>
            <div
              id="optical-list-view"
              class="rounded-sr-panel border border-sr-line bg-sr-surface overflow-hidden"
            >
              <.optic_table stream_id="optical-list-rows" rows={@streams.transceivers} />
            </div>
          <% true -> %>
            <div id="optical-fleet-map" class="grid grid-cols-1 gap-4 md:grid-cols-2 lg:grid-cols-3">
              <div
                :for={{device_uid, optics} <- @fleet_devices}
                class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 space-y-2"
              >
                <div class="flex items-center justify-between">
                  <.link
                    navigate={~p"/devices/#{device_uid}"}
                    class="font-medium text-sm text-sr-brand hover:underline"
                  >
                    {device_uid}
                  </.link>
                  <span class="font-mono text-xs text-sr-muted">{length(optics)} optics</span>
                </div>
                <div class="flex flex-wrap gap-1.5">
                  <button
                    :for={optic <- optics}
                    type="button"
                    phx-click="select_optic"
                    phx-value-id={optic.id}
                    class={[
                      "rounded px-2 py-0.5 text-[10px] font-mono",
                      health_pill_class(optic.health)
                    ]}
                    title={"#{optic.if_name}: #{optic.health}"}
                  >
                    {optic.if_name}
                  </button>
                </div>
              </div>
            </div>
        <% end %>

        <div
          :if={is_map(@selected_optic)}
          id="optical-drilldown-panel"
          class="rounded-sr-panel border border-sr-line bg-sr-surface p-5 space-y-3"
        >
          <div class="flex items-center justify-between">
            <div>
              <h2 class="text-base font-semibold text-sr-ink">
                {@selected_optic.device_uid} · {@selected_optic.if_name}
              </h2>
              <p class="text-xs text-sr-muted font-mono">
                {@selected_optic.form_factor} {@selected_optic.part_number} · S/N {@selected_optic.serial_number ||
                  "n/a"}
              </p>
            </div>
            <button
              type="button"
              phx-click="close_drilldown"
              class="rounded-sr-control border border-sr-line px-2.5 py-1 text-xs text-sr-muted hover:text-sr-ink"
            >
              Close
            </button>
          </div>
          <p class="text-xs text-sr-muted">
            Multi-month attenuation trend (sampled from active JetStream telemetry backend).
          </p>
          <.sparkline
            points={get_in(@selected_optic, [:history, :points]) || []}
            label="Multi-month RX optical attenuation trend"
            width={420}
            height={48}
          />
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr(:stream_id, :string, required: true)
  attr(:rows, :any, required: true)

  defp optic_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table class={ui_table_class(size: "xs", class: "w-full")}>
        <thead>
          <tr class="border-b border-sr-line text-left text-[11px] uppercase tracking-wider text-sr-muted">
            <th class="px-4 py-2">Device / Port</th>
            <th class="px-3 py-2">Optic</th>
            <th class="px-3 py-2">Flags</th>
            <th class="px-3 py-2">RX Power Margin</th>
            <th class="px-3 py-2">TX Power Margin</th>
            <th class="px-3 py-2">Temp / Bias</th>
            <th class="px-3 py-2">24h RX</th>
          </tr>
        </thead>
        <tbody id={@stream_id} phx-update="stream" class="divide-y divide-sr-line/60">
          <tr
            :for={{dom_id, optic} <- @rows}
            id={dom_id}
            class="hover:bg-sr-subtle/40 cursor-pointer"
            phx-click="select_optic"
            phx-value-id={optic.id}
          >
            <td class="px-4 py-2.5">
              <div class="font-medium text-xs text-sr-ink">{optic.device_uid}</div>
              <div class="font-mono text-[11px] text-sr-muted">{optic.if_name}</div>
            </td>
            <td class="px-3 py-2.5 text-xs">
              <div class="font-medium text-sr-ink">
                {optic.part_number || optic.form_factor || "n/a"}
              </div>
              <div class="text-[11px] text-sr-muted">
                {optic.vendor || ""} {optic.serial_number || ""}
              </div>
            </td>
            <td class="px-3 py-2.5">
              <div class="flex flex-wrap gap-1">
                <span class={[
                  "rounded px-1.5 py-0.5 text-[10px] font-semibold uppercase",
                  health_pill_class(optic.health)
                ]}>
                  {optic.health}
                </span>
                <span
                  :for={flag <- optic.margin_flags}
                  class="rounded border border-amber-500/30 bg-amber-500/15 px-1.5 py-0.5 text-[10px] font-medium text-amber-300"
                >
                  {flag}
                </span>
              </div>
            </td>
            <td class="px-3 py-2.5">
              <.power_margin_bar
                value={optic.rx_power_dbm}
                low_alarm={optic.rx_low_alarm_dbm}
                low_warn={optic.rx_low_warn_dbm}
                high_warn={optic.rx_high_warn_dbm}
                high_alarm={optic.rx_high_alarm_dbm}
                margin_db={optic.rx_margin_db}
                low_margin={optic.rx_low_margin}
                high_margin={optic.rx_high_margin}
                label="RX"
                health={optic.health}
              />
            </td>
            <td class="px-3 py-2.5">
              <.power_margin_bar
                value={optic.tx_power_dbm}
                low_alarm={optic.tx_low_alarm_dbm}
                low_warn={optic.tx_low_warn_dbm}
                high_warn={optic.tx_high_warn_dbm}
                high_alarm={optic.tx_high_alarm_dbm}
                margin_db={optic.tx_margin_db}
                low_margin={optic.tx_low_margin}
                high_margin={optic.tx_high_margin}
                label="TX"
                health={optic.health}
              />
            </td>
            <td class="px-3 py-2.5 font-mono text-[11px] text-sr-ink tabular-nums">
              <div>
                {if is_number(optic.temp_c), do: "#{Float.round(optic.temp_c * 1.0, 1)} C", else: "--"}
              </div>
              <div class="text-sr-muted">
                {if is_number(optic.bias_ma),
                  do: "#{Float.round(optic.bias_ma * 1.0, 1)} mA",
                  else: "--"}
              </div>
            </td>
            <td class="px-3 py-2.5">
              <.sparkline
                points={optic.rx_sparkline_24h || []}
                stroke_class={
                  if optic.health == "alert", do: "stroke-rose-400", else: "stroke-emerald-400"
                }
                label={"24h RX sparkline for #{optic.if_name}"}
              />
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp load_data(socket, scope) do
    case OpticalAndHardware.list_transceivers(scope, socket.assigns.filters) do
      {:ok, %{summary: summary, items: items, grouped: grouped}} ->
        fleet_devices =
          items
          |> Enum.group_by(& &1.device_uid, fn o ->
            %{id: o.id, if_name: o.if_name, health: o.health}
          end)
          |> Enum.sort_by(&elem(&1, 0))

        socket
        |> assign(:summary, summary)
        |> assign(:item_count, length(items))
        |> assign(:group_counts, %{
          alert: length(grouped.alert),
          warning: length(grouped.warning),
          no_readings: length(grouped.no_readings),
          ok: length(grouped.ok)
        })
        |> assign(:fleet_devices, fleet_devices)
        |> stream(:transceivers, items, reset: true)
        |> stream(:alert_transceivers, grouped.alert, reset: true)
        |> stream(:warning_transceivers, grouped.warning, reset: true)
        |> stream(:no_readings_transceivers, grouped.no_readings, reset: true)
        |> stream(:ok_transceivers, grouped.ok, reset: true)
        |> assign(:error, nil)

      {:error, :forbidden} ->
        assign(socket, :error, "You do not have permission to view optical transceivers.")

      {:error, _} ->
        assign(socket, :error, "Optical transceiver data is temporarily unavailable.")
    end
  end

  defp chip_class(active?, tone) do
    base =
      "inline-flex items-center rounded-full border px-2.5 py-1 text-xs font-medium transition-colors"

    cond do
      active? and tone == :rose -> "#{base} border-rose-500 bg-rose-500/20 text-rose-200"
      active? and tone == :amber -> "#{base} border-amber-500 bg-amber-500/20 text-amber-200"
      active? and tone == :emerald -> "#{base} border-emerald-500 bg-emerald-500/20 text-emerald-200"
      active? -> "#{base} border-sr-brand bg-sr-brand/20 text-sr-ink"
      true -> "#{base} border-sr-line bg-sr-surface text-sr-muted hover:text-sr-ink"
    end
  end
end
