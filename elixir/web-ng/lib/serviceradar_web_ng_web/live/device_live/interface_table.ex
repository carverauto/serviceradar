defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceTable do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components
  alias ServiceRadarWebNGWeb.Helpers.InterfaceTypes
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.OpticalHealthLive.Components, as: OpticalComponents

  @settings_unread_editable "Interface settings could not be loaded. Reload the page to change metrics."
  @settings_unread_readonly "Interface settings could not be loaded. Reload the page to try again."

  attr(:interfaces, :list, required: true)
  attr(:selected_interfaces, :any, required: true)
  attr(:favorited_interfaces, :any, required: true)
  attr(:device_uid, :string, required: true)
  attr(:timezone, :string, required: true)
  attr(:can_edit, :boolean, required: true)
  attr(:interface_metrics_busy, :boolean, required: true)
  attr(:lag_members_by_interface, :map, default: %{})

  def table(assigns) do
    all_uids =
      assigns.interfaces
      |> Enum.map(&Map.get(&1, "interface_uid"))
      |> Enum.filter(& &1)
      |> MapSet.new()

    all_selected =
      MapSet.size(all_uids) > 0 and MapSet.equal?(all_uids, assigns.selected_interfaces)

    interface_uid_by_name =
      Enum.reduce(assigns.interfaces, %{}, fn iface, acc ->
        uid = Map.get(iface, "interface_uid")
        label = interface_label(iface)

        if is_binary(uid) and is_binary(label) and label != "" do
          Map.put(acc, label, uid)
        else
          acc
        end
      end)

    assigns =
      assigns
      |> assign(:all_selected, all_selected)
      |> assign(:interface_uid_by_name, interface_uid_by_name)

    ~H"""
    <div class="sr-ui-table-shell">
      <table class={ui_table_class(size: "xs", class: "w-full")}>
        <thead class="sticky top-0 bg-sr-surface">
          <tr>
            <th class="w-8">
              <input
                type="checkbox"
                class={ui_checkbox_class(size: "xs")}
                checked={@all_selected}
                phx-click="toggle_select_all_interfaces"
              />
            </th>
            <th class="w-8 text-center" title="Favorite">
              <.icon name="hero-star" class="size-3 text-sr-muted" />
            </th>
            <th class="w-8 text-center" title="Metrics Collection">
              <.icon name="hero-chart-bar" class="size-3 text-sr-muted" />
            </th>
            <th class="text-xs">Interface</th>
            <th class="text-xs">ID</th>
            <th class="text-xs">IP Addresses</th>
            <th class="text-xs">MAC</th>
            <th class="text-xs">Type</th>
            <th class="text-xs">Speed</th>
            <th class="text-xs">DOM</th>
            <th class="text-xs">Status</th>
            <th class="text-xs">Last observed</th>
          </tr>
        </thead>
        <tbody>
          <%= for iface <- @interfaces do %>
            <% iface_uid = Map.get(iface, "interface_uid") %>
            <% is_selected =
              is_binary(iface_uid) and MapSet.member?(@selected_interfaces, iface_uid) %>
            <% is_favorited =
              is_binary(iface_uid) and MapSet.member?(@favorited_interfaces, iface_uid) %>
            <tr class={["hover:bg-sr-subtle/50", is_selected && "bg-sr-brand/5"]}>
              <td class="w-8">
                <input
                  :if={iface_uid}
                  type="checkbox"
                  class={ui_checkbox_class(size: "xs")}
                  checked={is_selected}
                  phx-click="toggle_interface_select"
                  phx-value-uid={iface_uid}
                />
              </td>
              <td class="w-8 text-center">
                <%= cond do %>
                  <% @can_edit && iface_uid -> %>
                    <.ui_button
                      type="button"
                      phx-click="toggle_interface_favorite"
                      phx-value-uid={iface_uid}
                      title={if is_favorited, do: "Remove from favorites", else: "Add to favorites"}
                      size="xs"
                      variant="ghost"
                      class="p-0"
                    >
                      <.icon
                        name={if is_favorited, do: "hero-star-solid", else: "hero-star"}
                        class={[
                          "size-4",
                          if(is_favorited,
                            do: "text-warning",
                            else: "text-sr-ink/30 hover:text-warning/70"
                          )
                        ]}
                      />
                    </.ui_button>
                  <% is_favorited -> %>
                    <.icon
                      name="hero-star-solid"
                      class="size-4 text-warning"
                      title="Favorited"
                    />
                  <% true -> %>
                <% end %>
              </td>
              <td class="w-8 text-center">
                <% metrics_enabled = Map.get(iface, "metrics_enabled", false) %>
                <% settings_unread = iface["settings_unread"] == true %>
                <% metrics_editable =
                  InterfaceData.metrics_editable?(iface, not metrics_enabled) %>
                <%= cond do %>
                  <% @can_edit && iface_uid && metrics_editable -> %>
                    <.ui_button
                      id={"interface-metrics-toggle-#{iface_uid}"}
                      type="button"
                      phx-click="toggle_interface_metrics"
                      phx-value-uid={iface_uid}
                      phx-disable-with="Saving..."
                      disabled={@interface_metrics_busy or settings_unread}
                      title={metric_toggle_title(iface, metrics_enabled)}
                      size="xs"
                      variant="ghost"
                      class="p-0"
                    >
                      <.icon
                        name={if metrics_enabled, do: "hero-chart-bar-solid", else: "hero-chart-bar"}
                        class={[
                          "size-4",
                          if(metrics_enabled,
                            do: "text-success hover:text-success/80",
                            else: "text-sr-ink/20 hover:text-success/70"
                          )
                        ]}
                      />
                    </.ui_button>
                  <% settings_unread -> %>
                    <span id={iface_uid && "interface-metrics-unavailable-#{iface_uid}"}>
                      <.icon
                        name="hero-exclamation-triangle"
                        class="size-4 text-warning"
                        title={unread_metrics_title()}
                      />
                    </span>
                  <% @can_edit && iface_uid -> %>
                    <span id={"interface-metrics-undiscovered-#{iface_uid}"}>
                      <.icon
                        name="hero-question-mark-circle"
                        class="size-4 text-sr-muted"
                        title={InterfaceData.discovery_guidance()}
                      />
                    </span>
                  <% metrics_enabled -> %>
                    <.icon
                      name="hero-chart-bar-solid"
                      class="size-4 text-success"
                      title="Metrics collection enabled"
                    />
                  <% true -> %>
                <% end %>
              </td>
              <td class="text-xs">
                <div class="flex flex-wrap items-center gap-1.5">
                  <.link
                    :if={iface_uid}
                    navigate={~p"/devices/#{@device_uid}/interfaces/#{iface_uid}"}
                    class="font-mono text-sr-brand hover:underline"
                    title={iface_uid}
                  >
                    {interface_label(iface)}
                  </.link>
                  <div :if={!iface_uid} class="font-mono" title="">
                    {interface_label(iface)}
                  </div>
                  <.ui_badge
                    :if={MetricsQuery.gnmi?(iface)}
                    data-testid="interface-source-gnmi"
                    size="xs"
                    variant="info"
                    title={gnmi_freshness_title(iface)}
                  >
                    gNMI
                  </.ui_badge>
                  <.ui_badge
                    :if={Map.get(iface, "internet_egress") == true}
                    size="xs"
                    variant="info"
                    title="Internet Egress"
                  >
                    {egress_badge_label(iface)}
                  </.ui_badge>
                </div>
                <RoutingL2Components.lag_member_badges
                  members={Map.get(@lag_members_by_interface, interface_label(iface), [])}
                  device_uid={@device_uid}
                  interface_uid_by_name={@interface_uid_by_name}
                />
                <div :if={interface_secondary(iface)} class="text-[11px] text-sr-muted">
                  {interface_secondary(iface)}
                </div>
              </td>
              <td class="text-xs font-mono text-sr-muted">
                {format_interface_id(iface)}
              </td>
              <td class="text-xs font-mono">{format_ip_addresses(iface)}</td>
              <td class="text-xs font-mono">{Map.get(iface, "if_phys_address") || "—"}</td>
              <td class="text-xs">{format_interface_type(iface)}</td>
              <td class="text-xs font-mono">{format_bps(interface_speed(iface))}</td>
              <td class="text-xs">
                <OpticalComponents.inline_dom_cell transceiver={Map.get(iface, "transceiver")} />
              </td>
              <td class="text-xs">
                <.interface_status_badges iface={iface} />
              </td>
              <td class="text-xs text-sr-muted">
                <% observed_at = iface["gnmi_last_observed_at"] || iface["timestamp"] %>
                <.user_time
                  :if={iface_uid && observed_at}
                  id={"device-interface-observed-#{iface_uid}"}
                  value={observed_at}
                  timezone={@timezone}
                  style={:compact}
                />
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp unread_metrics_title, do: @settings_unread_readonly

  defp metric_toggle_title(%{"settings_unread" => true}, _enabled), do: @settings_unread_editable

  defp metric_toggle_title(iface, enabled) do
    cond do
      MetricsQuery.gnmi?(iface) ->
        if enabled,
          do: "Disable gNMI collection for this interface",
          else: "Enable gNMI collection for this interface"

      InterfaceMetrics.sysmon?(iface) ->
        if enabled, do: "Hide Sysmon charts for this interface", else: "Show Sysmon charts for this interface"

      true ->
        if enabled, do: "Disable SNMP collection for this interface", else: "Enable SNMP collection for this interface"
    end
  end

  defp gnmi_freshness_title(iface) do
    case Map.get(iface, "gnmi_last_observed_at") do
      ts when is_binary(ts) and ts != "" -> "Streaming gNMI telemetry · last observed #{ts}"
      _ -> "Streaming gNMI telemetry"
    end
  end

  defp interface_label(iface) do
    iface
    |> interface_candidates()
    |> Enum.find(&present?/1)
    |> default_display()
  end

  defp interface_secondary(iface) do
    label = interface_label(iface)

    iface
    |> interface_secondary_candidates()
    |> Enum.find(fn value -> present?(value) and value != label end)
  end

  defp interface_candidates(iface) do
    [
      Map.get(iface, "if_name"),
      Map.get(iface, "if_descr"),
      Map.get(iface, "if_alias")
    ]
  end

  defp interface_secondary_candidates(iface) do
    [
      Map.get(iface, "if_descr"),
      Map.get(iface, "if_alias")
    ]
  end

  defp format_ip_addresses(iface) do
    iface
    |> Map.get("ip_addresses", [])
    |> case do
      list when is_list(list) and list != [] -> Enum.join(list, ", ")
      _ -> "—"
    end
  end

  defp format_interface_type(iface) do
    type = Map.get(iface, "if_type_name") || Map.get(iface, "interface_kind")
    InterfaceTypes.humanize(type)
  end

  defp interface_speed(iface) do
    Map.get(iface, "speed_bps") || Map.get(iface, "if_speed")
  end

  defp egress_badge_label(iface) do
    asn = Map.get(iface, "egress_upstream_asn")
    speed = Map.get(iface, "egress_port_speed_mbps") || speed_bps_to_mbps(interface_speed(iface))

    parts =
      ["Internet Egress"]
      |> then(fn acc -> if is_integer(asn) and asn > 0, do: acc ++ ["AS#{asn}"], else: acc end)
      |> then(fn acc ->
        if is_integer(speed) and speed > 0, do: acc ++ [format_egress_speed(speed)], else: acc
      end)

    Enum.join(parts, " · ")
  end

  defp speed_bps_to_mbps(bps) when is_integer(bps) and bps >= 1_000_000, do: div(bps, 1_000_000)
  defp speed_bps_to_mbps(_), do: nil

  defp format_egress_speed(mbps) when mbps >= 1_000 do
    if rem(mbps, 1_000) == 0,
      do: "#{div(mbps, 1_000)}G",
      else: "#{Float.round(mbps / 1_000, 1)}G"
  end

  defp format_egress_speed(mbps), do: "#{mbps}M"

  defp format_interface_id(iface) do
    # Try if_index first (SNMP interface index); never invent an if_index for gNMI.
    case Map.get(iface, "if_index") do
      nil ->
        case Map.get(iface, "interface_uid") do
          "gnmi:" <> _ -> "gNMI"
          uid -> truncate_interface_id(uid)
        end

      idx when is_integer(idx) ->
        Integer.to_string(idx)

      idx when is_binary(idx) ->
        idx

      _ ->
        "—"
    end
  end

  defp truncate_interface_id(nil), do: "—"
  defp truncate_interface_id(uid) when byte_size(uid) > 8, do: String.slice(uid, 0, 8) <> "…"
  defp truncate_interface_id(uid), do: uid

  # ---------------------------------------------------------------------------
  # Interface Status Badges Component
  # ---------------------------------------------------------------------------

  attr(:iface, :map, required: true)

  defp interface_status_badges(assigns) do
    oper_status = Map.get(assigns.iface, "if_oper_status")
    admin_status = Map.get(assigns.iface, "if_admin_status")

    assigns =
      assigns
      |> assign(:oper_status, oper_status)
      |> assign(:admin_status, admin_status)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <.oper_status_badge status={@oper_status} />
      <.admin_status_badge status={@admin_status} />
    </div>
    """
  end

  attr(:status, :any, required: true)

  defp oper_status_badge(assigns) do
    ~H"""
    <.ui_badge
      :if={@status != nil}
      size="xs"
      variant={oper_status_variant(@status)}
      class="min-w-[4.5rem]"
      title="Operational Status"
    >
      <.icon name={oper_status_icon(@status)} class="size-3" />
      {oper_status_text(@status)}
    </.ui_badge>
    <.ui_badge
      :if={@status == nil}
      size="xs"
      variant="ghost"
      class="min-w-[4.5rem]"
      title="Operational Status"
    >
      <.icon name="hero-question-mark-circle" class="size-3" /> Unknown
    </.ui_badge>
    """
  end

  attr(:status, :any, required: true)

  defp admin_status_badge(assigns) do
    ~H"""
    <.ui_badge
      :if={@status != nil}
      size="xs"
      variant={admin_status_variant(@status)}
      class="min-w-[5rem]"
      title="Admin Status"
    >
      <.icon name={admin_status_icon(@status)} class="size-3" />
      {admin_status_text(@status)}
    </.ui_badge>
    """
  end

  # Operational status styling (1=up, 2=down, 3=testing)
  defp oper_status_variant(1), do: "success"
  defp oper_status_variant(2), do: "error"
  defp oper_status_variant(3), do: "warning"
  defp oper_status_variant(_), do: "ghost"

  # Use distinct icons for color-blind accessibility
  defp oper_status_icon(1), do: "hero-arrow-up-circle"
  defp oper_status_icon(2), do: "hero-arrow-down-circle"
  defp oper_status_icon(3), do: "hero-beaker"
  defp oper_status_icon(_), do: "hero-question-mark-circle"

  defp oper_status_text(1), do: "Up"
  defp oper_status_text(2), do: "Down"
  defp oper_status_text(3), do: "Testing"
  defp oper_status_text(_), do: "Unknown"

  # Admin status styling
  defp admin_status_variant(1), do: "success"
  defp admin_status_variant(2), do: "warning"
  defp admin_status_variant(3), do: "info"
  defp admin_status_variant(_), do: "ghost"

  defp admin_status_icon(1), do: "hero-check-circle"
  defp admin_status_icon(2), do: "hero-pause-circle"
  defp admin_status_icon(3), do: "hero-beaker"
  defp admin_status_icon(_), do: "hero-question-mark-circle"

  defp admin_status_text(1), do: "Enabled"
  defp admin_status_text(2), do: "Disabled"
  defp admin_status_text(3), do: "Testing"
  defp admin_status_text(_), do: "Unknown"

  defp format_bps(nil), do: "—"

  defp format_bps(bps) when is_number(bps) do
    cond do
      bps >= 1_000_000_000_000 -> "#{Float.round(bps / 1_000_000_000_000 * 1.0, 1)} Tbps"
      bps >= 1_000_000_000 -> "#{Float.round(bps / 1_000_000_000 * 1.0, 1)} Gbps"
      bps >= 1_000_000 -> "#{Float.round(bps / 1_000_000 * 1.0, 1)} Mbps"
      bps >= 1_000 -> "#{Float.round(bps / 1_000 * 1.0, 1)} Kbps"
      true -> "#{bps} bps"
    end
  end

  defp default_display(nil), do: "—"
  defp default_display(""), do: "—"
  defp default_display(value), do: value

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)
end
