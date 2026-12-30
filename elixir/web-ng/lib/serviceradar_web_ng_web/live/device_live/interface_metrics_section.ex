defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsSection do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  attr(:metrics, :map, required: true)
  attr(:time_range, :string, default: nil)
  attr(:device_uid, :string, required: true)
  attr(:timezone, :string, required: true)
  attr(:snmp_polling_source, :map, default: nil)
  attr(:interface_metrics_busy, :boolean, default: false)
  attr(:can_edit, :boolean, required: true)

  @time_ranges [
    {"last_15m", "15m"},
    {"last_1h", "1h"},
    {"last_6h", "6h"},
    {"last_24h", "24h"}
  ]

  def interface_metrics_section(assigns) do
    gnmi_auto_preview? = Map.get(assigns.metrics, :gnmi_auto_preview, false)
    gnmi_active? = gnmi_auto_preview? or Map.get(assigns.metrics, :has_gnmi, false)
    gnmi_interface_count = Map.get(assigns.metrics, :gnmi_interface_count, 0)
    has_panels? = assigns.metrics.panels != [] or Map.get(assigns.metrics, :gnmi_extra_panels, []) != []
    has_gauges? = Map.get(assigns.metrics, :gnmi_gauges, []) != []

    active_time_range =
      assigns.time_range || Map.get(assigns.metrics, :time_range) || if(gnmi_active?, do: "last_1h", else: "last_24h")

    assigns =
      assigns
      |> assign(:gnmi_auto_preview?, gnmi_auto_preview?)
      |> assign(:gnmi_active?, gnmi_active?)
      |> assign(:gnmi_interface_count, gnmi_interface_count)
      |> assign(:has_panels?, has_panels?)
      |> assign(:has_gauges?, has_gauges?)
      |> assign(:active_time_range, active_time_range)
      |> assign(:time_ranges, @time_ranges)

    ~H"""
    <div class="rounded-xl border border-sr-line bg-sr-surface mb-4">
      <div class="px-4 py-3 border-b border-sr-line flex flex-wrap items-center justify-between gap-2">
        <div class="flex flex-wrap items-center gap-2">
          <.icon name="hero-chart-bar" class="size-4 text-sr-brand" />
          <span class="text-sm font-semibold">
            {if @gnmi_auto_preview?,
              do: "Live gNMI Streaming Metrics",
              else: "Favorited Interface Metrics"}
          </span>
          <.ui_badge :if={@gnmi_active?} variant="info" size="xs">gNMI</.ui_badge>
          <span
            :if={@gnmi_active?}
            id="gnmi-live-stream-indicator"
            class="inline-flex items-center gap-1.5 rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[11px] font-medium text-emerald-400"
            title="Streaming live updates over LiveView WebSocket every 10 seconds"
          >
            <span class="size-1.5 rounded-full bg-emerald-400 animate-pulse" /> Live · 10s
          </span>
          <span
            :if={!@gnmi_auto_preview? && @metrics.favorited_count > 0}
            class="text-xs text-sr-muted"
          >
            ({@metrics.favorited_count} favorited)
          </span>
          <span :if={@gnmi_auto_preview?} class="text-xs text-sr-muted">
            {@gnmi_interface_count} active interface(s) · Star interfaces below to pin favorites
          </span>
        </div>
        <div
          :if={@gnmi_active?}
          id="interface-metrics-window-selector"
          class="flex items-center gap-1"
        >
          <button
            :for={{value, label} <- @time_ranges}
            type="button"
            phx-click="set_interface_metrics_time_range"
            phx-value-range={value}
            class={[
              "rounded-md px-2 py-0.5 text-xs font-medium transition-colors",
              if(@active_time_range == value,
                do: "bg-sr-brand text-white",
                else: "text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
              )
            ]}
          >
            {label}
          </button>
        </div>
      </div>

      <%!-- No favorited interfaces (only shown when not auto-previewing gNMI) --%>
      <div :if={!@metrics.has_favorited && !@gnmi_auto_preview?} class="p-6 text-center">
        <.icon name="hero-star" class="size-10 text-sr-ink/20 mx-auto" />
        <p class="text-sm text-sr-muted mt-2">
          No favorited interfaces yet.
        </p>
        <p class="text-xs text-sr-muted mt-1">
          Star interfaces in the table below to see their metrics here.
        </p>
      </div>

      <%!-- Error state --%>
      <div :if={@metrics.error} class="p-4">
        <div class={ui_alert_class("error")}>
          <.icon name="hero-exclamation-triangle" class="size-4" />
          <span class="text-sm">{@metrics.error}</span>
        </div>
      </div>

      <%!-- Message state (no data available) --%>
      <div
        :if={
          (@metrics.has_favorited || @gnmi_auto_preview?) && !@has_panels? && !@has_gauges? &&
            !@metrics.error
        }
        class="p-6 text-center"
      >
        <.icon name="hero-chart-bar" class="size-10 text-sr-ink/20 mx-auto" />
        <p class="text-sm text-sr-muted mt-2">
          {Map.get(@metrics, :message, "No metrics data available for favorited interfaces.")}
        </p>
        <p
          :if={@can_edit and Map.get(@metrics, :action) == :enable_favorited_metrics}
          class="text-xs text-sr-muted mt-1"
        >
          Starring an interface does not start SNMP polling. Enable collection to poll the
          counters saved for each SNMP interface, or its discovered defaults if none are saved.
        </p>
        <p
          :if={
            Map.get(@metrics, :action) not in [:enable_favorited_metrics, :sysmon, :gnmi, :discover]
          }
          class="text-xs text-sr-muted mt-1"
        >
          Samples appear after the assigned SNMP agent polls this device.
        </p>
        <p
          :if={
            Map.get(@metrics, :action) not in [:sysmon, :gnmi] and is_map(@snmp_polling_source) and
              @snmp_polling_source.source != :none
          }
          class="text-xs text-sr-muted mt-1"
        >
          Polling source: {@snmp_polling_source.source_label}
          <span :if={@snmp_polling_source.profile_name}>
            · {@snmp_polling_source.profile_name}
          </span>
        </p>
        <.ui_button
          :if={@can_edit and Map.get(@metrics, :action) == :enable_favorited_metrics}
          id="enable-favorited-interface-metrics"
          type="button"
          size="sm"
          variant="primary"
          class="mt-3"
          phx-click="enable_favorited_interface_metrics"
          phx-disable-with="Saving..."
          disabled={@interface_metrics_busy}
        >
          Enable collection
        </.ui_button>
      </div>

      <%!-- gNMI MTU & Trustworthy Link Utilization Gauges --%>
      <div
        :if={Map.get(@metrics, :gnmi_gauges, []) != []}
        id="gnmi-interface-gauges"
        class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3 px-4 pt-4"
      >
        <div
          :for={gauge <- Map.get(@metrics, :gnmi_gauges, [])}
          class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3 flex items-center justify-between gap-3"
        >
          <div>
            <div class="text-xs font-mono text-sr-ink">{gauge.interface}</div>
            <div class="text-[11px] text-sr-muted mt-0.5">
              <span :if={is_integer(gauge.mtu)}>MTU {gauge.mtu} B</span>
              <span :if={is_integer(gauge.mtu) and is_float(gauge.utilization_pct)}> · </span>
              <span :if={is_float(gauge.utilization_pct)}>
                Utilization {gauge.utilization_pct}%
              </span>
            </div>
          </div>
          <.ui_badge variant="info" size="xs">gNMI</.ui_badge>
        </div>
      </div>

      <%!-- One full-width row per chart so traffic / in-pkt / out-pkt stay stacked. --%>
      <div
        :if={@metrics.panels != [] or Map.get(@metrics, :gnmi_extra_panels, []) != []}
        id="favorited-interface-metrics-stack"
        class={favorited_metrics_stack_class()}
      >
        <%= for {panel, idx} <- Enum.with_index(@metrics.panels ++ Map.get(@metrics, :gnmi_extra_panels, [])) do %>
          <div
            id={"favorited-interface-metrics-row-#{panel.id}-#{idx}"}
            class="w-full min-w-0"
            data-interface-label={Map.get(panel.assigns, :interface_label, "Interface Metrics")}
          >
            <.live_component
              module={panel.plugin}
              id={"interface-metrics-#{@device_uid}-#{panel.id}-#{idx}"}
              title={Map.get(panel.assigns, :interface_label, "Interface Metrics")}
              panel_assigns={
                panel.assigns
                |> Map.put(:compact, false)
                |> Map.put(:timezone, @timezone)
              }
            />
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  def favorited_metrics_stack_class do
    "flex w-full flex-col gap-4 p-4"
  end
end
