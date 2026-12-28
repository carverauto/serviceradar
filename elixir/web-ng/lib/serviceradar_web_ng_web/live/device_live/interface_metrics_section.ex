defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsSection do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  attr(:metrics, :map, required: true)
  attr(:device_uid, :string, required: true)
  attr(:timezone, :string, required: true)
  attr(:snmp_polling_source, :map, default: nil)
  attr(:interface_metrics_busy, :boolean, default: false)
  attr(:can_edit, :boolean, required: true)

  def interface_metrics_section(assigns) do
    ~H"""
    <div class="rounded-xl border border-sr-line bg-sr-surface mb-4">
      <div class="px-4 py-3 border-b border-sr-line flex items-center justify-between">
        <div class="flex items-center gap-2">
          <.icon name="hero-chart-bar" class="size-4 text-sr-brand" />
          <span class="text-sm font-semibold">Favorited Interface Metrics</span>
          <span :if={@metrics.favorited_count > 0} class="text-xs text-sr-muted">
            ({@metrics.favorited_count} favorited)
          </span>
        </div>
      </div>

      <%!-- No favorited interfaces --%>
      <div :if={!@metrics.has_favorited} class="p-6 text-center">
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
        :if={@metrics.has_favorited && @metrics.panels == [] && !@metrics.error}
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
          :if={Map.get(@metrics, :action) not in [:enable_favorited_metrics, :sysmon, :discover]}
          class="text-xs text-sr-muted mt-1"
        >
          Samples appear after the assigned SNMP agent polls this device.
        </p>
        <p
          :if={
            Map.get(@metrics, :action) != :sysmon and is_map(@snmp_polling_source) and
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

      <%!-- One full-width row per chart so traffic / in-pkt / out-pkt stay stacked. --%>
      <div
        :if={@metrics.panels != []}
        id="favorited-interface-metrics-stack"
        class={favorited_metrics_stack_class()}
      >
        <%= for {panel, idx} <- Enum.with_index(@metrics.panels) do %>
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
