defmodule ServiceRadarWebNGWeb.LogLive.AlertsTable do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias Phoenix.LiveView.JS
  alias ServiceRadar.Observability.EventTitle
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.SnmpDisplay

  attr(:id, :string, required: true)
  attr(:alerts, :list, default: [])
  attr(:alert_evaluation_mode, :atom, required: true)
  attr(:selectable?, :boolean, default: false)
  attr(:selection, :any, default: nil)
  attr(:timezone, :string, required: true)

  def alerts_table(assigns) do
    assigns =
      assigns
      |> assign(:colspan, if(assigns.selectable?, do: 5, else: 4))
      |> assign(:alert_evaluation_active?, assigns.alert_evaluation_mode == :active)

    ~H"""
    <div class="sr-ui-table-shell">
      <table id={@id} class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
        <thead>
          <tr>
            <th :if={@selectable?} class="w-10 bg-sr-subtle/60">
              <input
                type="checkbox"
                id={"#{@id}-select-all"}
                checked={@alerts != [] and MapSet.size(@selection) >= length(@alerts)}
                phx-click="alert_select_all"
                aria-label="Select every alert on this page"
                class="size-4 cursor-pointer accent-sr-brand"
              />
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-40">
              Time
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-24">
              Severity
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-28">
              Status
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60">
              Title
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@alerts == []}>
            <td colspan={@colspan} class="text-sm text-sr-muted py-8 text-center">
              <%= if @alert_evaluation_active? do %>
                No alerts found.
              <% else %>
                <div data-testid="alerts-table-not-activated" class="space-y-1">
                  <p class="font-medium text-sr-ink">
                    Alert evaluation is not activated ({@alert_evaluation_mode}).
                  </p>
                  <p class="text-xs text-sr-muted">
                    Set <code class="font-mono">core.alertEvaluation.mode=active</code>
                    or review
                    <.link navigate={~p"/settings/rules?#{%{tab: "alerts"}}"} class="underline">
                      Alert Rules
                    </.link>
                    to activate evaluation.
                  </p>
                </div>
              <% end %>
            </td>
          </tr>

          <%= for {alert, idx} <- Enum.with_index(@alerts) do %>
            <tr
              id={"#{@id}-row-#{idx}"}
              class="hover:bg-sr-subtle/40 transition-colors"
            >
              <td :if={@selectable?} class="w-10">
                <input
                  type="checkbox"
                  id={"#{@id}-select-#{idx}"}
                  checked={alert_selected?(@selection, alert_id(alert))}
                  phx-click="alert_select_toggle"
                  phx-value-id={alert_id(alert)}
                  aria-label={"Select alert " <> String.slice(to_string(alert_id(alert)), 0, 8)}
                  class="size-4 cursor-pointer accent-sr-brand"
                />
              </td>
              <td
                class="whitespace-nowrap text-xs font-mono cursor-pointer"
                phx-click={JS.navigate(~p"/alerts/#{alert_id(alert)}")}
              >
                <% time = Panel.timestamp_meta(alert_timestamp(alert)) %>
                <.user_time
                  id={
                    "alert-time-#{@id}-row-#{Panel.signal_time_key(alert, ["alert_id", "id"], idx)}"
                  }
                  value={time.value}
                  timezone={@timezone}
                  style={:full}
                  fallback={time.fallback}
                />
              </td>
              <td class="whitespace-nowrap text-xs">
                <.alert_severity_badge value={Map.get(alert, "severity")} />
              </td>
              <td class="whitespace-nowrap text-xs">
                <.alert_status_badge value={Map.get(alert, "status")} />
              </td>
              <td
                class="text-xs truncate max-w-[36rem] cursor-pointer"
                title={alert_title(alert)}
                phx-click={JS.navigate(~p"/alerts/#{alert_id(alert)}")}
              >
                {SnmpDisplay.line(alert_title(alert))}
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp alert_selected?(%MapSet{} = selection, id) when is_binary(id), do: MapSet.member?(selection, id)
  defp alert_selected?(_selection, _id), do: false

  attr(:value, :any, default: nil)

  defp alert_severity_badge(assigns) do
    variant = alert_severity_variant(assigns.value)
    label = alert_severity_label(assigns.value)

    assigns = assigns |> assign(:variant, variant) |> assign(:label, label)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
    """
  end

  defp alert_severity_variant(value) do
    case normalize_alert_severity(value) do
      s when s in ["emergency", "critical"] -> "error"
      s when s in ["warning"] -> "warning"
      s when s in ["info"] -> "info"
      _ -> "ghost"
    end
  end

  defp alert_severity_label(nil), do: "—"
  defp alert_severity_label(""), do: "—"
  defp alert_severity_label(value) when is_binary(value), do: value
  defp alert_severity_label(value), do: to_string(value)

  defp normalize_alert_severity(nil), do: ""
  defp normalize_alert_severity(v) when is_binary(v), do: v |> String.trim() |> String.downcase()
  defp normalize_alert_severity(v), do: v |> to_string() |> normalize_alert_severity()

  attr(:value, :any, default: nil)

  defp alert_status_badge(assigns) do
    variant = alert_status_variant(assigns.value)
    label = alert_status_label(assigns.value)

    assigns = assigns |> assign(:variant, variant) |> assign(:label, label)

    ~H"""
    <.ui_badge variant={@variant} size="xs">{@label}</.ui_badge>
    """
  end

  defp alert_status_variant(value) do
    case normalize_alert_status(value) do
      "pending" -> "warning"
      "acknowledged" -> "info"
      "resolved" -> "success"
      "escalated" -> "error"
      "suppressed" -> "ghost"
      _ -> "ghost"
    end
  end

  defp alert_status_label(nil), do: "—"
  defp alert_status_label(""), do: "—"
  defp alert_status_label(value) when is_binary(value), do: String.capitalize(value)
  defp alert_status_label(value), do: value |> to_string() |> String.capitalize()

  defp normalize_alert_status(nil), do: ""
  defp normalize_alert_status(v) when is_binary(v), do: String.downcase(v)
  defp normalize_alert_status(v), do: v |> to_string() |> normalize_alert_status()

  def alert_id(alert) do
    Map.get(alert, "id") || Map.get(alert, "alert_id") || "unknown"
  end

  defp alert_title(alert) do
    EventTitle.alert_title(alert)
  end

  defp alert_timestamp(alert) do
    raw = Map.get(alert, "triggered_at") || Map.get(alert, "timestamp")

    case Panel.parse_srql_datetime(raw) do
      {:ok, datetime} -> datetime
      _ -> raw
    end
  end
end
