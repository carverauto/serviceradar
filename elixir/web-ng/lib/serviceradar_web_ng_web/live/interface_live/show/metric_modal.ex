defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.MetricModal do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings

  alias ServiceRadar.Inventory.InterfaceMetrics

  attr :form, :any, required: true
  attr :metric_name, :string, required: true
  attr :interface, :map, default: nil

  def metric_settings_modal(assigns) do
    # Extract interface speed for percentage threshold context
    interface_speed_bps = InterfaceMetrics.link_speed_bps(assigns.interface)

    assigns =
      assigns
      |> assign(:interface_speed_bps, interface_speed_bps)
      |> assign(:has_speed_data, has_interface_speed?(assigns.interface))
      |> assign(:octets, InterfaceMetrics.octet_counter?(assigns.metric_name))
      |> assign(:percentage_available, percentage_available?(assigns.metric_name, assigns.interface))
      |> assign(:unit, threshold_unit(assigns.form[:threshold_type].value, assigns.metric_name))

    ~H"""
    <dialog
      id="interface-metric-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_metric_modal"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-lg">
        <form method="dialog">
          <.ui_icon_button
            phx-click="close_metric_modal"
            size="sm"
            variant="ghost"
            class="absolute right-2 top-2"
          >
            x
          </.ui_icon_button>
        </form>

        <h3 class="text-lg font-bold">Configure {@metric_name} metric</h3>
        <p class="text-sm text-sr-muted mt-1">
          Tune event creation and alert promotion for this metric.
        </p>

        <.form
          for={@form}
          id="metric-settings-form"
          phx-submit="save_metric_settings"
          phx-change="update_threshold_form"
          class="space-y-6 mt-4"
        >
          <input type="hidden" name="metric[name]" value={@metric_name} />

          <div class="space-y-3">
            <div class="flex items-center justify-between">
              <div>
                <span class="text-sm font-semibold">Event Threshold</span>
                <p class="text-xs text-sr-muted">
                  Create an event when this metric crosses the threshold.
                </p>
              </div>
              <input type="hidden" name="metric[enabled]" value="false" />
              <input
                type="checkbox"
                name="metric[enabled]"
                value="true"
                class={ui_toggle_class(class: "toggle-info")}
                checked={Phoenix.HTML.Form.normalize_value("checkbox", @form[:enabled].value)}
              />
            </div>

            <%!-- Threshold Type Selector --%>
            <div class="flex flex-col gap-1.5">
              <label class="flex items-center justify-between gap-2">
                <span class="text-xs font-medium text-sr-ink font-medium">Threshold Type</span>
                <span
                  :if={@octets and !@has_speed_data}
                  class="text-xs text-sr-muted text-warning text-xs"
                >
                  <.icon name="hero-exclamation-triangle-mini" class="size-3" />
                  Interface speed unknown
                </span>
              </label>
              <div class="flex gap-2">
                <label class={[
                  "flex flex-1 cursor-pointer items-center justify-center gap-1.5 rounded-sr-control border px-3 py-2 text-sm font-semibold transition-colors",
                  @form[:threshold_type].value != "percentage" &&
                    "border-transparent bg-sr-brand text-sr-on-brand shadow-sr-button",
                  @form[:threshold_type].value == "percentage" &&
                    "border-sr-line bg-transparent text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
                ]}>
                  <input
                    type="radio"
                    name="metric[threshold_type]"
                    value="absolute"
                    class="hidden"
                    checked={@form[:threshold_type].value != "percentage"}
                  />
                  <.icon name="hero-cube" class="size-4" />
                  Absolute ({threshold_unit("absolute", @metric_name)})
                </label>
                <label class={[
                  "flex flex-1 cursor-pointer items-center justify-center gap-1.5 rounded-sr-control border px-3 py-2 text-sm font-semibold transition-colors",
                  @form[:threshold_type].value == "percentage" &&
                    "border-transparent bg-sr-brand text-sr-on-brand shadow-sr-button",
                  @form[:threshold_type].value != "percentage" &&
                    "border-sr-line bg-transparent text-sr-muted hover:bg-sr-subtle hover:text-sr-ink",
                  !@percentage_available && "pointer-events-none opacity-50"
                ]}>
                  <input
                    type="radio"
                    name="metric[threshold_type]"
                    value="percentage"
                    class="hidden"
                    checked={@form[:threshold_type].value == "percentage"}
                    disabled={!@percentage_available}
                  />
                  <.icon name="hero-chart-pie" class="size-4" /> Percentage (% of speed)
                </label>
              </div>
              <p
                :if={invalid_percentage?(@metric_name, @form[:threshold_type].value)}
                class="text-xs text-warning"
              >
                This percentage is not evaluated because this counter does not measure octets.
                Select Absolute to use the threshold.
              </p>
              <div
                :if={@octets and @has_speed_data}
                class="flex items-center justify-between gap-2"
              >
                <span class="text-xs text-sr-muted">
                  Interface speed: {format_bps(@interface_speed_bps) || "Unknown"}
                </span>
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Comparison</span>
                </label>
                <select name="metric[comparison]" class={ui_field_class(size: "sm", class: "w-full")}>
                  <option value="">Select condition</option>
                  <option value="gt" selected={@form[:comparison].value == "gt"}>
                    Greater than (&gt;)
                  </option>
                  <option value="gte" selected={@form[:comparison].value == "gte"}>
                    Greater or equal (&ge;)
                  </option>
                  <option value="lt" selected={@form[:comparison].value == "lt"}>
                    Less than (&lt;)
                  </option>
                  <option value="lte" selected={@form[:comparison].value == "lte"}>
                    Less or equal (&le;)
                  </option>
                  <option value="eq" selected={@form[:comparison].value == "eq"}>
                    Equal to (=)
                  </option>
                  <.stored_option value={@form[:comparison].value} known={~w(gt gte lt lte eq)} />
                </select>
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">
                    {threshold_value_label(@form[:threshold_type].value)}
                  </span>
                </label>
                <div class={ui_join_class(class: "w-full")}>
                  <input
                    type="number"
                    name="metric[value]"
                    value={@form[:value].value}
                    placeholder={threshold_placeholder(@unit)}
                    min={if @form[:threshold_type].value == "percentage", do: "0", else: nil}
                    max={if @form[:threshold_type].value == "percentage", do: "100", else: nil}
                    step="any"
                    class={ui_field_class(size: "sm", class: "w-full sr-ui-join-item")}
                  />
                  <span class="inline-flex min-h-9 items-center rounded-r-sr-control border border-l-0 border-sr-line bg-sr-subtle px-3 text-sm text-sr-muted">
                    {@unit}
                  </span>
                </div>
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Duration (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[duration_seconds]"
                  value={@form[:duration_seconds].value}
                  placeholder="0"
                  min="0"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Event Severity</span>
                </label>
                <select
                  name="metric[event_severity]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="info" selected={@form[:event_severity].value == "info"}>
                    Info
                  </option>
                  <option value="warning" selected={@form[:event_severity].value == "warning"}>
                    Warning
                  </option>
                  <option value="critical" selected={@form[:event_severity].value == "critical"}>
                    Critical
                  </option>
                  <option value="emergency" selected={@form[:event_severity].value == "emergency"}>
                    Emergency
                  </option>
                  <.stored_option
                    value={@form[:event_severity].value}
                    known={~w(info warning critical emergency)}
                  />
                </select>
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Event Message</span>
                </label>
                <input
                  type="text"
                  name="metric[event_message]"
                  value={@form[:event_message].value}
                  placeholder="Optional message override"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>
          </div>

          <div class="sr-ui-divider text-xs text-sr-muted">Alert Promotion</div>

          <div class="space-y-3">
            <div class="flex items-center justify-between">
              <div>
                <span class="text-sm font-semibold">Enable Alerts</span>
                <p class="text-xs text-sr-muted">
                  Promote metric events into alerts when thresholds are met.
                </p>
              </div>
              <input
                type="checkbox"
                name="metric[alert_enabled]"
                value="true"
                class={ui_toggle_class(class: "toggle-success")}
                checked={@form[:alert_enabled].value}
              />
            </div>

            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Event Count</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_threshold]"
                  value={@form[:alert_threshold].value}
                  min="1"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Window (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_window_seconds]"
                  value={@form[:alert_window_seconds].value}
                  min="1"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Cooldown (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_cooldown_seconds]"
                  value={@form[:alert_cooldown_seconds].value}
                  min="0"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Renotify (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_renotify_seconds]"
                  value={@form[:alert_renotify_seconds].value}
                  min="0"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Alert Severity</span>
                </label>
                <select
                  name="metric[alert_severity]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option :if={@form[:alert_severity].value == ""} value="" selected>
                    Select severity
                  </option>
                  <option value="info" selected={@form[:alert_severity].value == "info"}>
                    Info
                  </option>
                  <option value="warning" selected={@form[:alert_severity].value == "warning"}>
                    Warning
                  </option>
                  <option value="critical" selected={@form[:alert_severity].value == "critical"}>
                    Critical
                  </option>
                  <option value="emergency" selected={@form[:alert_severity].value == "emergency"}>
                    Emergency
                  </option>
                  <.stored_option
                    value={@form[:alert_severity].value}
                    known={~w(info warning critical emergency)}
                  />
                </select>
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Alert Title</span>
                </label>
                <input
                  type="text"
                  name="metric[alert_title]"
                  value={@form[:alert_title].value}
                  placeholder="Optional title override"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Alert Description</span>
                </label>
                <input
                  type="text"
                  name="metric[alert_description]"
                  value={@form[:alert_description].value}
                  placeholder="Optional description override"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>
          </div>

          <div class="sr-ui-modal-action">
            <.ui_button type="button" phx-click="close_metric_modal" size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" variant="primary">
              <.icon name="hero-check" class="size-4" /> Save Settings
            </.ui_button>
          </div>
        </.form>
      </div>
      <form method="dialog" class="sr-ui-modal-backdrop">
        <button phx-click="close_metric_modal">close</button>
      </form>
    </dialog>
    """
  end

  attr :value, :any, required: true
  attr :known, :list, required: true

  defp stored_option(assigns) do
    ~H"""
    <option :if={@value not in [nil, "" | @known]} value={@value} selected>{@value}</option>
    """
  end
end
