defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Page do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Components
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Data
  import ServiceRadarWebNGWeb.InterfaceLive.Show.MetricModal
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings
  import ServiceRadarWebNGWeb.NorthboundActionComponents, only: [northbound_action_history: 1]

  alias ServiceRadarWebNG.Gnmi.DeviceCollection
  alias ServiceRadarWebNGWeb.Helpers.InterfaceTypes
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm

  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql} hide_breadcrumb={true}>
      <div class="container mx-auto px-4 py-6 max-w-6xl">
        <%!-- Breadcrumb --%>
        <nav class="text-sm  mb-4">
          <ul>
            <li><.link navigate={~p"/devices"}>Devices</.link></li>
            <li>
              <.link navigate={~p"/devices/#{@device_uid}"}>
                {if @device, do: device_name(@device), else: "Device"}
              </.link>
            </li>
            <li>
              <.link navigate={~p"/devices/#{@device_uid}?tab=interfaces"}>Interfaces</.link>
            </li>
            <li class="text-sr-muted">{@interface_uid}</li>
          </ul>
        </nav>

        <%!-- Loading State --%>
        <div :if={@loading} class="flex items-center justify-center py-12">
          <.ui_spinner size="lg" />
        </div>

        <%!-- Error State --%>
        <div :if={@error && !@loading} class={ui_alert_class(variant: "error", class: "mb-4")}>
          <.icon name="hero-exclamation-triangle" class="size-5" />
          <span>{@error}</span>
        </div>

        <%!-- Interface Details --%>
        <div :if={@interface && !@loading} class="space-y-6">
          <%!-- Header Card --%>
          <div class="sr-ui-card bg-sr-surface border border-sr-line">
            <div class="sr-ui-card-body">
              <div class="flex items-start justify-between">
                <div>
                  <h1 class="text-2xl font-bold">{interface_name(@interface)}</h1>
                  <p :if={interface_description(@interface)} class="text-sr-muted mt-1">
                    {interface_description(@interface)}
                  </p>
                </div>
                <div class="flex gap-2 items-center">
                  <% is_favorited = settings_value(@settings, :favorited) %>
                  <%= cond do %>
                    <% @can_update_devices -> %>
                      <.ui_icon_button
                        type="button"
                        size="sm"
                        variant="ghost"
                        class={if(is_favorited, do: "text-amber-500", else: "text-sr-muted/50")}
                        phx-click="toggle_favorite"
                        title={if is_favorited, do: "Remove from favorites", else: "Add to favorites"}
                        aria-label={
                          if is_favorited, do: "Remove from favorites", else: "Add to favorites"
                        }
                      >
                        <.icon
                          name={if is_favorited, do: "hero-star-solid", else: "hero-star"}
                          class="size-5"
                        />
                      </.ui_icon_button>
                    <% is_favorited -> %>
                      <.icon
                        name="hero-star-solid"
                        class="size-5 text-amber-500"
                        title="Favorited"
                      />
                    <% true -> %>
                  <% end %>
                  <.interface_status_badge
                    oper_status={Map.get(@interface, "if_oper_status")}
                    admin_status={Map.get(@interface, "if_admin_status")}
                  />
                </div>
              </div>
            </div>
          </div>

          <%!-- Metrics Graphs Section (positioned at top, below header) --%>
          <div
            :if={@metrics_loading || @metrics.panels != [] || @metrics.error || @metrics.message}
            id="interface-metrics-history-card"
            class="sr-ui-card bg-sr-surface border border-sr-line"
          >
            <div class="sr-ui-card-body">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <h2 class="sr-ui-card-title text-lg flex flex-wrap items-center gap-2">
                  <.icon name="hero-chart-bar" class="size-5 text-sr-brand" /> Metrics History
                  <.ui_badge :if={@metric_source == :gnmi} variant="info" size="xs">gNMI</.ui_badge>
                  <span
                    :if={@metric_source == :gnmi}
                    id="interface-gnmi-live-indicator"
                    class="inline-flex items-center gap-1.5 rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2 py-0.5 text-[11px] font-medium text-emerald-400"
                    title="Streaming live updates over LiveView WebSocket every 10 seconds"
                  >
                    <span class="size-1.5 rounded-full bg-emerald-400 animate-pulse" /> Live · 10s
                  </span>
                </h2>
                <div
                  :if={@metric_source == :gnmi}
                  id="interface-detail-window-selector"
                  class="flex items-center gap-1"
                >
                  <% active_range = Map.get(assigns, :metrics_time_range) || "last_1h" %>
                  <button
                    :for={
                      {value, label} <- [
                        {"last_15m", "15m"},
                        {"last_1h", "1h"},
                        {"last_6h", "6h"},
                        {"last_24h", "24h"}
                      ]
                    }
                    type="button"
                    phx-click="set_interface_metrics_time_range"
                    phx-value-range={value}
                    class={[
                      "rounded-md px-2 py-0.5 text-xs font-medium transition-colors",
                      if(active_range == value,
                        do: "bg-sr-brand text-white",
                        else: "text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
                      )
                    ]}
                  >
                    {label}
                  </button>
                </div>
              </div>

              <%!-- Loading state --%>
              <div
                :if={
                  @metrics_loading && @metrics.panels == [] && is_nil(@metrics.message) &&
                    is_nil(@metrics.error)
                }
                id="interface-metrics-loading"
                class="flex items-center justify-center gap-2 py-8 text-sm text-sr-muted"
              >
                <.ui_spinner size="sm" />
                <span>Loading interface metrics…</span>
              </div>

              <%!-- Error state --%>
              <div :if={@metrics.error} class="py-4">
                <div class={ui_alert_class("error")}>
                  <.icon name="hero-exclamation-triangle" class="size-4" />
                  <span class="text-sm">{@metrics.error}</span>
                </div>
              </div>

              <%!-- Empty-state message --%>
              <div :if={@metrics.message && @metrics.panels == [] && !@metrics.error} class="py-4">
                <div class={ui_alert_class("info")}>
                  <.icon name="hero-information-circle" class="size-4" />
                  <span class="text-sm">{@metrics.message}</span>
                </div>
              </div>

              <%!-- Metrics panels --%>
              <div :if={@metrics.panels != []} class="space-y-4">
                <%= for {panel, idx} <- Enum.with_index(@metrics.panels) do %>
                  <.live_component
                    module={panel.plugin}
                    id={"interface-detail-metrics-#{@interface_uid}-#{panel.id}-#{idx}"}
                    title={panel.title || "Metrics"}
                    panel_assigns={
                      panel.assigns
                      |> Map.put(:compact, false)
                      |> Map.put(:timezone, @current_scope.user.timezone)
                    }
                  />
                <% end %>
              </div>
            </div>
          </div>

          <.northbound_action_history
            :if={@can_view_northbound_history}
            title="Action History"
            subtitle="Recent actions for this interface"
            entries={@northbound_history}
            error={@northbound_history_error}
            empty_message="No action invocations have been recorded for this interface yet."
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />

          <%!-- Properties Grid --%>
          <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <%!-- Basic Information --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body">
                <h2 class="sr-ui-card-title text-lg">
                  <.icon name="hero-information-circle" class="size-5 text-sr-brand" />
                  Basic Information
                </h2>
                <div class="divide-y divide-sr-line">
                  <.property_row label="Interface ID" value={format_interface_id(@interface)} />
                  <.property_row label="Name" value={Map.get(@interface, "if_name")} />
                  <.property_row label="Description" value={Map.get(@interface, "if_descr")} />
                  <.property_row label="Alias" value={Map.get(@interface, "if_alias")} />
                  <.property_row
                    label="Type"
                    value={InterfaceTypes.humanize(Map.get(@interface, "if_type_name"))}
                    value_title={Map.get(@interface, "if_type_name")}
                  />
                  <.property_row label="ifIndex" value={Map.get(@interface, "if_index")} />
                  <.property_row label="Interface UID" value={@interface_uid} monospace />
                </div>
              </div>
            </div>

            <%!-- Network Information --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body">
                <h2 class="sr-ui-card-title text-lg">
                  <.icon name="hero-globe-alt" class="size-5 text-sr-brand" /> Network Information
                </h2>
                <div class="divide-y divide-sr-line">
                  <.property_row
                    label="MAC Address"
                    value={Map.get(@interface, "if_phys_address")}
                    monospace
                  />
                  <.property_row label="IP Addresses" value={format_ip_list(@interface)} monospace />
                  <.property_row label="Speed" value={format_speed(@interface)} />
                  <.property_row label="Duplex" value={Map.get(@interface, "duplex")} />
                  <.property_row label="MTU" value={Map.get(@interface, "if_mtu")} />
                </div>
              </div>
            </div>

            <%!-- Internet Egress Designation --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line lg:col-span-2">
              <div class="sr-ui-card-body">
                <% egress_enabled = settings_value(@settings, :internet_egress) == true %>
                <% egress_asn = settings_raw_value(@settings, :egress_upstream_asn) %>
                <% egress_vantage = settings_raw_value(@settings, :egress_vantage_id) %>
                <% egress_speed = settings_raw_value(@settings, :egress_port_speed_mbps) %>
                <div class="flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <h2 class="sr-ui-card-title text-lg">
                      <.icon name="hero-arrow-up-right" class="size-5 text-sr-brand" />
                      Internet Egress Designation
                    </h2>
                    <p class="text-xs text-sr-muted mt-0.5">
                      Manually designate this interface as an Internet egress for Dgraph inside-to-outside stitching and ServiceRadar Atlas.
                    </p>
                  </div>
                  <div class="flex flex-wrap items-center gap-2">
                    <.ui_badge
                      :if={egress_enabled}
                      size="sm"
                      variant="info"
                      id="interface-internet-egress-badge"
                    >
                      Internet Egress <span :if={is_integer(egress_asn)}>· AS{egress_asn}</span>
                      <span :if={is_integer(egress_speed)}>· {format_mbps(egress_speed)}</span>
                    </.ui_badge>
                    <.ui_badge :if={!egress_enabled} size="sm" variant="ghost">
                      Not designated
                    </.ui_badge>
                  </div>
                </div>

                <%= if @can_update_devices do %>
                  <.form
                    for={@egress_form}
                    id="interface-egress-form"
                    phx-submit="save_egress_settings"
                    class="mt-4 space-y-4 border-t border-sr-line pt-4"
                  >
                    <input type="hidden" name="egress[internet_egress]" value="false" />
                    <label class="inline-flex items-center gap-2.5 cursor-pointer">
                      <input
                        type="checkbox"
                        name="egress[internet_egress]"
                        value="true"
                        checked={@egress_form[:internet_egress].value in [true, "true", "on", "1"]}
                        class={ui_toggle_class(class: "toggle-info")}
                      />
                      <span class="text-sm font-medium text-sr-ink">
                        Designate as Internet Egress
                      </span>
                    </label>

                    <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
                      <div class="flex flex-col gap-1.5">
                        <label class="text-xs font-medium text-sr-ink" for="egress-upstream-asn">
                          Upstream ISP ASN (optional)
                        </label>
                        <input
                          id="egress-upstream-asn"
                          type="number"
                          min="1"
                          name="egress[egress_upstream_asn]"
                          value={@egress_form[:egress_upstream_asn].value}
                          placeholder="e.g., 174"
                          class={ui_field_class(size: "sm", mono: true)}
                        />
                      </div>

                      <div class="flex flex-col gap-1.5">
                        <label class="text-xs font-medium text-sr-ink" for="egress-vantage-id">
                          Horizon Vantage ID (optional)
                        </label>
                        <input
                          id="egress-vantage-id"
                          type="text"
                          name="egress[egress_vantage_id]"
                          value={@egress_form[:egress_vantage_id].value}
                          placeholder="e.g., vantage-1b3a6111"
                          class={ui_field_class(size: "sm", mono: true)}
                        />
                      </div>

                      <div class="flex flex-col gap-1.5">
                        <label class="text-xs font-medium text-sr-ink" for="egress-port-speed-mbps">
                          Port Speed (Mbps, optional)
                        </label>
                        <input
                          id="egress-port-speed-mbps"
                          type="number"
                          min="1"
                          name="egress[egress_port_speed_mbps]"
                          value={@egress_form[:egress_port_speed_mbps].value}
                          placeholder={egress_speed_placeholder(@interface)}
                          class={ui_field_class(size: "sm", mono: true)}
                        />
                      </div>
                    </div>

                    <div class="flex items-center justify-end gap-2">
                      <.ui_button type="submit" size="sm" variant="primary">
                        <.icon name="hero-check" class="size-4" /> Save Egress Settings
                      </.ui_button>
                    </div>
                  </.form>
                <% else %>
                  <div
                    :if={egress_enabled}
                    class="mt-4 grid grid-cols-1 sm:grid-cols-3 gap-4 border-t border-sr-line pt-3 text-xs"
                  >
                    <div>
                      <span class="text-sr-muted">Upstream ASN:</span>
                      <span class="font-mono ml-1">{if egress_asn, do: "AS#{egress_asn}", else: "Auto"}</span>
                    </div>
                    <div>
                      <span class="text-sr-muted">Vantage ID:</span>
                      <span class="font-mono ml-1">{egress_vantage || "Auto"}</span>
                    </div>
                    <div>
                      <span class="text-sr-muted">Port Speed:</span>
                      <span class="font-mono ml-1">{if egress_speed,
                        do: format_mbps(egress_speed),
                        else: "Auto"}</span>
                    </div>
                  </div>
                <% end %>
              </div>
            </div>

            <%!-- Metrics Collection --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line lg:col-span-2">
              <div class="sr-ui-card-body">
                <h2 class="sr-ui-card-title text-lg">
                  <.icon name="hero-chart-bar" class="size-5 text-sr-brand" />
                  {if @metric_source == :sysmon, do: "Interface Charts", else: "Metrics Collection"}
                </h2>
                <div class="divide-y divide-sr-line">
                  <% selected_metrics = MetricsQuery.selection(@settings, @metric_source) %>
                  <.gnmi_counters
                    :if={@metric_source == :gnmi}
                    enabled={@settings == nil or Map.get(@settings, :metrics_enabled) != false}
                    selected_counters={gnmi_selected_counters(@settings)}
                    scope_mode={Map.get(assigns, :gnmi_interface_scope_mode, :all)}
                    revoked={@settings_access_revoked}
                    can_edit={@can_update_devices}
                  />
                  <.sysmon_metrics
                    :if={@metric_source == :sysmon}
                    metrics={@available_metrics}
                    selected={selected_metrics}
                    revoked={@settings_access_revoked}
                    can_edit={@can_update_devices}
                  />
                  <div :if={@metric_source == :snmp && @available_metrics != []} class="py-3">
                    <div class="flex items-start justify-between gap-4">
                      <p class="text-xs text-sr-muted">
                        Enable SNMP collection per metric and configure events and alerts.
                      </p>
                      <% enabled = MetricsQuery.enabled?(@settings, @metric_source) %>
                      <.ui_badge size="sm" variant={if(enabled, do: "success", else: "ghost")}>
                        {if enabled, do: "Enabled", else: "Disabled"}
                      </.ui_badge>
                    </div>
                    <p :if={selected_metrics == []} class="text-xs text-warning mt-2">
                      Select at least one metric to enable collection.
                    </p>
                  </div>
                  <div
                    :if={@metric_source == :snmp && @available_metrics != []}
                    class="py-3 space-y-3"
                  >
                    <h3 class="text-sm font-medium">Available Metrics</h3>
                    <div class="grid grid-cols-1 sm:grid-cols-2 gap-2">
                      <.available_metric_card
                        :for={metric <- @available_metrics}
                        metric={metric}
                        enabled={metric_selected?(metric, selected_metrics)}
                        can_edit={@can_update_devices}
                        event_enabled={metric_event_enabled?(@settings, metric, @interface)}
                        alert_enabled={metric_alert_enabled?(@settings, metric, @interface)}
                        threshold_skipped={
                          invalid_percentage?(
                            metric_raw_name(metric),
                            config_value(
                              MetricThresholdForm.threshold_config(@settings, metric),
                              :threshold_type
                            )
                          )
                        }
                      />
                    </div>
                  </div>
                  <div :if={@metric_source != :gnmi && @available_metrics == []} class="py-3">
                    <div class="flex items-start gap-2 text-sr-muted">
                      <.icon name="hero-question-mark-circle" class="size-4 mt-0.5" />
                      <div>
                        <span class="text-sm">Available metrics unknown</span>
                        <p class="text-xs mt-0.5">
                          No SNMP counters were reported for this interface. Check SNMP access and run interface discovery.
                        </p>
                      </div>
                    </div>
                  </div>
                  <%!-- Chart Groups Section --%>
                  <% metric_groups = chart_groups(@settings, @metric_source) %>
                  <div
                    :if={@available_metrics != [] || metric_groups != []}
                    class="py-3 space-y-3 border-t border-sr-line"
                  >
                    <div class="flex flex-wrap items-center justify-between gap-2">
                      <div>
                        <h3 class="text-sm font-medium">Composite Charts</h3>
                        <p class="text-xs text-sr-muted">
                          Show metrics with the same units on one chart.
                        </p>
                      </div>
                      <.ui_button
                        :if={@can_update_devices}
                        type="button"
                        size="xs"
                        variant="primary"
                        phx-click="open_group_modal"
                        disabled={@available_metrics == []}
                      >
                        <.icon name="hero-plus-mini" class="size-3" /> New Group
                      </.ui_button>
                    </div>
                    <div :if={metric_groups != []} class="space-y-2">
                      <.chart_group_card
                        :for={group <- metric_groups}
                        group={group}
                        can_edit={@can_update_devices}
                        available_metrics={@available_metrics}
                      />
                    </div>
                    <div :if={metric_groups == []} class="text-xs text-sr-muted">
                      No chart groups configured. Create a group to combine multiple metrics on a single chart.
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <.metric_settings_modal
            :if={@can_update_devices and @metric_modal_open}
            form={@metric_form}
            metric_name={@metric_modal_metric}
            interface={@interface}
          />

          <.chart_group_modal
            :if={@can_update_devices and @group_modal_open}
            form={@group_form}
            group={@group_modal_group}
            available_metrics={@available_metrics}
            selected_metrics={MetricsQuery.selection(@settings, @metric_source)}
          />
        </div>

        <%!-- Not Found State --%>
        <div :if={!@interface && !@loading && !@error} class="text-center py-12">
          <.icon name="hero-question-mark-circle" class="size-16 text-sr-ink/30 mx-auto" />
          <h3 class="text-lg font-semibold mt-4">Interface Not Found</h3>
          <p class="text-sr-muted mt-2">
            The requested interface could not be found. Check SNMP access and run interface discovery.
          </p>
          <.ui_button navigate={~p"/devices/#{@device_uid}"} size="sm" variant="primary" class="mt-4">
            Back to Device
          </.ui_button>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp gnmi_selected_counters(nil), do: DeviceCollection.default_counters()

  defp gnmi_selected_counters(settings) do
    case DeviceCollection.normalize_counters(Map.get(settings, :metrics_selected) || []) do
      {:ok, []} ->
        if Map.get(settings, :metrics_enabled) == false,
          do: [],
          else: DeviceCollection.default_counters()

      {:ok, list} ->
        list

      _ ->
        DeviceCollection.default_counters()
    end
  end
end
