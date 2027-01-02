defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  attr(:device_row, :map, default: nil)
  attr(:active_tab, :string, required: true)
  attr(:software_tab_visible, :boolean, default: false)
  attr(:snmp_visible, :boolean, default: false)
  attr(:has_virtualization_guests, :boolean, default: false)
  attr(:has_ifaces, :boolean, default: false)
  attr(:has_flows, :boolean, default: false)
  attr(:details_loading, :boolean, default: false)
  attr(:interface_availability, :atom, default: :unavailable)
  attr(:flow_availability, :atom, default: :unavailable)
  attr(:has_logs, :boolean, default: false)
  attr(:has_snmp_traps, :boolean, default: false)
  attr(:sysmon_presence, :boolean, default: false)
  attr(:active_fingerprint_tab_visible, :boolean, default: false)
  attr(:process_listeners_tab_visible, :boolean, default: false)
  attr(:has_mtr, :boolean, default: false)
  attr(:has_hardware_health, :boolean, default: false)
  attr(:has_hardware_inventory, :boolean, default: false)
  attr(:power_tab_visible, :boolean, default: false)
  attr(:can_view_l2, :boolean, default: false)
  attr(:can_view_routing, :boolean, default: false)
  attr(:configs_tab_visible, :boolean, default: false)
  attr(:interfaces_count, :any, default: nil)
  attr(:guests_count, :any, default: nil)
  attr(:process_listeners_count, :any, default: nil)
  attr(:events_count, :any, default: nil)
  attr(:open_alerts_count, :any, default: nil)
  attr(:logs_count, :any, default: nil)

  def device_tabs(assigns) do
    overview_item = tab_item("details", "Overview", "hero-document-text", true)
    groups = build_groups(assigns)

    visible_groups =
      Enum.filter(
        [
          %{key: :network, label: "Network", items: groups.network},
          %{key: :system, label: "System", items: groups.system},
          %{key: :observability, label: "Observability", items: groups.observability}
        ],
        &(&1.items != [])
      )

    all_items = [overview_item | Enum.flat_map(visible_groups, & &1.items)]
    active_item = Enum.find(all_items, overview_item, &(&1.id == assigns.active_tab))

    assigns =
      assigns
      |> assign(:overview_item, overview_item)
      |> assign(:visible_groups, visible_groups)
      |> assign(:active_item, active_item)

    ~H"""
    <div
      :if={is_map(@device_row)}
      class="min-w-0 lg:sticky lg:top-[calc(var(--sr-ops-topbar-offset,var(--sr-ops-topbar-height,4rem))+1rem)] lg:max-h-[calc(100dvh-var(--sr-ops-topbar-offset,var(--sr-ops-topbar-height,4rem))-2rem)] lg:overflow-y-auto lg:overscroll-contain"
    >
      <input
        type="checkbox"
        id="device-sections-drawer"
        class="peer sr-only lg:hidden"
      />
      <label
        for="device-sections-drawer"
        class={[
          "flex cursor-pointer items-center justify-between gap-3 rounded-xl border border-sr-line bg-sr-surface px-3.5 py-2.5 text-sm transition-colors hover:bg-sr-subtle/50",
          "lg:hidden",
          "peer-focus-visible:outline-2 peer-focus-visible:outline-offset-2 peer-focus-visible:outline-sr-focus",
          "peer-checked:rounded-b-none peer-checked:border-b-0"
        ]}
      >
        <span class="flex min-w-0 items-center gap-2">
          <span class="text-xs font-medium text-sr-muted">Section:</span>
          <.icon name={@active_item.icon} class="size-4 shrink-0 text-sr-brand" />
          <span class="truncate font-semibold text-sr-ink">{@active_item.label}</span>
        </span>
        <span class="flex shrink-0 items-center gap-1.5 text-xs text-sr-muted">
          <span class="sr-only">Toggle device sections menu</span>
          <.icon name="hero-bars-3" class="size-4" />
        </span>
      </label>

      <aside class="hidden peer-checked:block lg:block rounded-xl max-lg:rounded-t-none border border-sr-line bg-sr-surface p-2">
        <nav id="device-tabs-nav" aria-label="Device sections" class="space-y-0.5">
          <.rail_item item={@overview_item} active={@active_tab == @overview_item.id} />

          <div :for={group <- @visible_groups} data-nav-group={group.key}>
            <div
              id={"device-nav-group-#{group.key}"}
              class="px-2.5 pt-3 pb-1 text-[11px] font-semibold uppercase tracking-wide text-sr-ink/45"
            >
              {group.label}
            </div>
            <ul aria-labelledby={"device-nav-group-#{group.key}"} class="space-y-0.5">
              <li :for={item <- group.items}>
                <.rail_item item={item} active={@active_tab == item.id} />
              </li>
            </ul>
          </div>
        </nav>
      </aside>
    </div>
    """
  end

  attr(:item, :map, required: true)
  attr(:active, :boolean, required: true)

  defp rail_item(%{item: %{navigate?: true}} = assigns) do
    ~H"""
    <.link
      id={@item.dom_id}
      navigate={@item.navigate}
      aria-current={@active && "page"}
      class={rail_item_classes(@active, false)}
    >
      <.icon name={@item.icon} class={rail_icon_classes(@active)} />
      <span class="min-w-0 flex-1 truncate">{@item.label}</span>
      <.rail_badge badge={@item.badge} active={@active} id={@item.id} />
    </.link>
    """
  end

  defp rail_item(assigns) do
    ~H"""
    <button
      id={@item.dom_id}
      type="button"
      phx-click="switch_tab"
      phx-value-tab={@item.id}
      disabled={@item.disabled}
      title={@item.title}
      aria-current={@active && "true"}
      class={rail_item_classes(@active, @item.disabled)}
    >
      <.ui_spinner :if={@item.spinner} size="xs" class="shrink-0" />
      <.icon :if={!@item.spinner} name={@item.icon} class={rail_icon_classes(@active)} />
      <span class="min-w-0 flex-1 truncate">{@item.label}</span>
      <.rail_badge badge={@item.badge} active={@active} id={@item.id} />
    </button>
    """
  end

  attr(:badge, :any, default: nil)
  attr(:active, :boolean, default: false)
  attr(:id, :string, required: true)

  defp rail_badge(assigns) do
    assigns = assign(assigns, :formatted_badge, format_badge(assigns.badge))

    ~H"""
    <span
      :if={is_binary(@formatted_badge)}
      data-tab-badge={@id}
      class={[
        "ml-auto shrink-0 rounded-full px-1.5 py-0.5 text-[11px] font-medium leading-none tabular-nums",
        if(@active, do: "bg-sr-subtle text-sr-ink", else: "bg-sr-subtle/80 text-sr-muted")
      ]}
    >
      {@formatted_badge}
      <span :if={@id == "alerts"} class="sr-only">open</span>
    </span>
    """
  end

  defp format_badge(count) when is_integer(count) and count > 99, do: "99+"
  defp format_badge(count) when is_integer(count) and count > 0, do: Integer.to_string(count)

  defp format_badge(label) when is_binary(label) do
    case String.trim(label) do
      "" -> nil
      "0" -> nil
      trimmed -> trimmed
    end
  end

  defp format_badge(_), do: nil

  defp rail_item_classes(active, disabled) do
    [
      "relative flex w-full items-center gap-2.5 rounded-lg border px-2.5 py-2 text-left text-sm transition-colors",
      "focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-sr-focus",
      cond do
        disabled ->
          "cursor-not-allowed border-transparent text-sr-muted opacity-60"

        active ->
          "border-sr-line bg-sr-control font-semibold text-sr-ink shadow-xs before:pointer-events-none before:absolute before:inset-y-2 before:left-0 before:rounded-full before:border-l-2 before:border-sr-brand"

        true ->
          "border-transparent text-sr-muted hover:bg-sr-subtle/70 hover:text-sr-ink"
      end
    ]
  end

  defp rail_icon_classes(true), do: "size-4 shrink-0 text-sr-brand"
  defp rail_icon_classes(false), do: "size-4 shrink-0 opacity-75"

  defp build_groups(assigns) do
    uid = if is_map(assigns.device_row), do: Map.get(assigns.device_row, "uid")

    network =
      Enum.reject(
        [
          tab_item(
            "interfaces",
            "Interfaces",
            "hero-server-stack",
            assigns.has_ifaces or (assigns.details_loading and assigns.active_tab == "interfaces"),
            disabled: !assigns.has_ifaces,
            spinner: !assigns.has_ifaces,
            title: availability_title("Interfaces", assigns.interface_availability, assigns.details_loading),
            badge: if(assigns.has_ifaces, do: assigns.interfaces_count)
          ),
          tab_item("l2", "L2 Switching", "hero-squares-plus", assigns.can_view_l2),
          tab_item("routing", "Routing", "hero-globe-alt", assigns.can_view_routing),
          nav_item(
            "configs",
            "Configs",
            "hero-wrench-screwdriver",
            assigns.configs_tab_visible and is_binary(uid),
            if(is_binary(uid), do: ~p"/devices/#{uid}/configs"),
            dom_id: "device-configs-tab"
          ),
          tab_item(
            "flows",
            "Flows",
            "hero-arrows-right-left",
            assigns.has_flows or (assigns.details_loading and assigns.active_tab == "flows"),
            disabled: !assigns.has_flows,
            spinner: !assigns.has_flows,
            title: availability_title("Flows", assigns.flow_availability, assigns.details_loading)
          ),
          tab_item("snmp", "SNMP", "hero-cpu-chip", assigns.snmp_visible),
          tab_item("mtr", "MTR", "hero-signal", assigns.has_mtr),
          tab_item(
            "active-fingerprint",
            "Active Fingerprint",
            "hero-finger-print",
            assigns.active_fingerprint_tab_visible
          )
        ],
        &is_nil/1
      )

    system =
      Enum.reject(
        [
          tab_item("health", "Health", "hero-heart", assigns.has_hardware_health),
          tab_item("hardware_inventory", "Inventory", "hero-server", assigns.has_hardware_inventory),
          nav_item(
            "power",
            "Power",
            "hero-bolt",
            assigns.power_tab_visible and is_binary(uid),
            if(is_binary(uid), do: ~p"/devices/#{uid}/power")
          ),
          tab_item("software", "Software", "hero-cube", assigns.software_tab_visible),
          tab_item("guests", "Guests", "hero-squares-2x2", assigns.has_virtualization_guests,
            badge: assigns.guests_count
          ),
          tab_item(
            "process-listeners",
            "Process Listeners",
            "hero-command-line",
            assigns.process_listeners_tab_visible,
            badge: assigns.process_listeners_count
          ),
          tab_item("profiles", "Profiles", "hero-cog-6-tooth", assigns.sysmon_presence)
        ],
        &is_nil/1
      )

    observability =
      Enum.reject(
        [
          tab_item("events", "Events", "hero-bolt", true, badge: assigns.events_count),
          tab_item("alerts", "Alerts", "hero-bell-alert", true, badge: assigns.open_alerts_count),
          tab_item("logs", "Logs", "hero-clipboard-document-list", assigns.has_logs, badge: assigns.logs_count),
          tab_item("snmp_traps", "SNMP Traps", "hero-radio", assigns.has_snmp_traps)
        ],
        &is_nil/1
      )

    %{network: network, system: system, observability: observability}
  end

  defp tab_item(id, label, icon, visible, opts \\ [])
  defp tab_item(_id, _label, _icon, false, _opts), do: nil

  defp tab_item(id, label, icon, true, opts) do
    %{
      id: id,
      label: label,
      icon: icon,
      dom_id: Keyword.get(opts, :dom_id, "device-tab-#{id}"),
      disabled: Keyword.get(opts, :disabled, false),
      spinner: Keyword.get(opts, :spinner, false),
      title: Keyword.get(opts, :title),
      badge: Keyword.get(opts, :badge),
      navigate?: false
    }
  end

  defp nav_item(id, label, icon, visible, path, opts \\ [])
  defp nav_item(_id, _label, _icon, false, _path, _opts), do: nil

  defp nav_item(id, label, icon, true, path, opts) do
    %{
      id: id,
      label: label,
      icon: icon,
      dom_id: Keyword.get(opts, :dom_id, "device-tab-#{id}"),
      disabled: false,
      spinner: false,
      title: nil,
      badge: Keyword.get(opts, :badge),
      navigate?: true,
      navigate: path
    }
  end

  defp availability_title(label, _availability, true), do: "Checking #{availability_subject(label)} availability"

  defp availability_title(label, :unknown, false) do
    "#{String.capitalize(availability_subject(label))} availability was inconclusive; open to retry"
  end

  defp availability_title(label, _availability, false), do: "Open #{String.downcase(label)}"

  defp availability_subject("Interfaces"), do: "interface"
  defp availability_subject(label), do: String.downcase(label)
end
