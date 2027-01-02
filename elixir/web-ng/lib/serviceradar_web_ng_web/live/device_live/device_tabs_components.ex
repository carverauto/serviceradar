defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  @system_tabs ~w(health hardware_inventory power software guests process-listeners profiles)
  @network_tabs ~w(interfaces l2 routing configs flows snmp mtr active-fingerprint)
  @observability_tabs ~w(events alerts logs snmp_traps)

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

  def device_tabs(assigns) do
    categories = build_categories(assigns)
    active_category = category_for_tab(assigns.active_tab)
    active_sub_tabs = Map.get(categories, active_category, [])

    visible_categories =
      Enum.filter(
        [
          %{key: :overview, label: "Overview", icon: "hero-document-text", items: [%{id: "details"}]},
          %{key: :system, label: "System", icon: "hero-cpu-chip", items: categories.system},
          %{key: :network, label: "Network", icon: "hero-globe-alt", items: categories.network},
          %{key: :observability, label: "Observability", icon: "hero-bell-alert", items: categories.observability}
        ],
        &(&1.items != [])
      )

    assigns =
      assigns
      |> assign(:visible_categories, visible_categories)
      |> assign(:active_category, active_category)
      |> assign(:active_sub_tabs, active_sub_tabs)

    ~H"""
    <div :if={is_map(@device_row)} id="device-tabs-nav">
      <div class="sr-ui-tabs sr-ui-tabs-boxed" role="tablist" aria-label="Device sections">
        <%= for category <- @visible_categories do %>
          <.category_tab
            category={category}
            active={@active_category == category.key}
          />
        <% end %>
      </div>

      <div
        :if={@active_category != :overview and @active_sub_tabs != []}
        id="device-sub-tabs"
        class="mt-2 flex flex-wrap items-center gap-1 rounded-lg border border-sr-line/70 bg-sr-subtle/30 p-1.5"
        role="tablist"
        aria-label="Section views"
      >
        <%= for item <- @active_sub_tabs do %>
          <.sub_tab item={item} active={@active_tab == item.id} />
        <% end %>
      </div>
    </div>
    """
  end

  @doc false
  def category_for_tab(tab) when tab in @system_tabs, do: :system
  def category_for_tab(tab) when tab in @network_tabs, do: :network
  def category_for_tab(tab) when tab in @observability_tabs, do: :observability
  def category_for_tab(_tab), do: :overview

  attr(:category, :map, required: true)
  attr(:active, :boolean, required: true)

  defp category_tab(%{category: %{key: :overview}} = assigns) do
    ~H"""
    <button
      id="device-tab-category-overview"
      data-tab-category="overview"
      type="button"
      role="tab"
      aria-selected={to_string(@active)}
      phx-click="switch_tab"
      phx-value-tab="details"
      class={["sr-ui-tab", @active && "sr-ui-tab-active"]}
    >
      <.icon name={@category.icon} class="size-4 mr-1.5" /> {@category.label}
    </button>
    """
  end

  defp category_tab(assigns) do
    category = assigns.category
    enabled_switch = Enum.find(category.items, fn item -> not Map.get(item, :navigate?) and not item.disabled end)
    only_nav = single_navigate_item(category.items)
    all_disabled? = is_nil(enabled_switch) and is_nil(only_nav)

    assigns =
      assigns
      |> assign(:cat_id, "device-tab-category-#{category.key}")
      |> assign(:cat_key, Atom.to_string(category.key))
      |> assign(:enabled_switch, enabled_switch)
      |> assign(:only_nav, only_nav)
      |> assign(:all_disabled, all_disabled?)

    ~H"""
    <%= cond do %>
      <% not is_nil(@enabled_switch) -> %>
        <button
          id={@cat_id}
          data-tab-category={@cat_key}
          type="button"
          role="tab"
          aria-selected={to_string(@active)}
          phx-click="switch_tab"
          phx-value-tab={@enabled_switch.id}
          class={["sr-ui-tab", @active && "sr-ui-tab-active"]}
        >
          <.icon name={@category.icon} class="size-4 mr-1.5" /> {@category.label}
        </button>
      <% not is_nil(@only_nav) -> %>
        <.link
          id={@cat_id}
          data-tab-category={@cat_key}
          navigate={@only_nav.navigate}
          class={["sr-ui-tab", @active && "sr-ui-tab-active"]}
        >
          <.icon name={@category.icon} class="size-4 mr-1.5" /> {@category.label}
        </.link>
      <% true -> %>
        <button
          id={@cat_id}
          data-tab-category={@cat_key}
          type="button"
          role="tab"
          aria-selected={to_string(@active)}
          disabled={@all_disabled}
          class={["sr-ui-tab opacity-60", @active && "sr-ui-tab-active"]}
        >
          <.ui_spinner size="xs" class="mr-1.5" /> {@category.label}
        </button>
    <% end %>
    """
  end

  attr(:item, :map, required: true)
  attr(:active, :boolean, required: true)

  defp sub_tab(%{item: %{navigate?: true}} = assigns) do
    ~H"""
    <.link
      id={@item.dom_id}
      navigate={@item.navigate}
      class="sr-ui-tab min-h-8 px-2.5 py-1 text-xs"
    >
      <.icon name={@item.icon} class="size-3.5 mr-1.5" /> {@item.label}
    </.link>
    """
  end

  defp sub_tab(assigns) do
    ~H"""
    <button
      id={@item.dom_id}
      type="button"
      role="tab"
      aria-selected={to_string(@active)}
      phx-click="switch_tab"
      phx-value-tab={@item.id}
      disabled={@item.disabled}
      title={@item.title}
      class={[
        "sr-ui-tab min-h-8 px-2.5 py-1 text-xs",
        @active && "sr-ui-tab-active",
        @item.disabled && "opacity-60"
      ]}
    >
      <.ui_spinner :if={@item.spinner} size="xs" class="mr-1.5" />
      <.icon :if={!@item.spinner} name={@item.icon} class="size-3.5 mr-1.5" /> {@item.label}
    </button>
    """
  end

  defp build_categories(assigns) do
    uid = if is_map(assigns.device_row), do: Map.get(assigns.device_row, "uid")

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
          tab_item("guests", "Guests", "hero-squares-2x2", assigns.has_virtualization_guests),
          tab_item("process-listeners", "Process Listeners", "hero-command-line", assigns.process_listeners_tab_visible),
          tab_item("profiles", "Profiles", "hero-cog-6-tooth", assigns.sysmon_presence)
        ],
        &is_nil/1
      )

    network =
      Enum.reject(
        [
          tab_item("interfaces", "Interfaces", "hero-server-stack", assigns.has_ifaces or assigns.details_loading,
            disabled: !assigns.has_ifaces,
            spinner: !assigns.has_ifaces,
            title: availability_title("Interfaces", assigns.interface_availability, assigns.details_loading)
          ),
          tab_item("l2", "L2 Switching", "hero-squares-plus", assigns.can_view_l2, dom_id: "device-tab-l2"),
          tab_item("routing", "Routing", "hero-globe-alt", assigns.can_view_routing, dom_id: "device-tab-routing"),
          nav_item(
            "configs",
            "Configs",
            "hero-wrench-screwdriver",
            assigns.configs_tab_visible and is_binary(uid),
            if(is_binary(uid), do: ~p"/devices/#{uid}/configs"),
            dom_id: "device-configs-tab"
          ),
          tab_item("flows", "Flows", "hero-arrows-right-left", assigns.has_flows or assigns.details_loading,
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

    observability =
      Enum.reject(
        [
          tab_item("events", "Events", "hero-bolt", true),
          tab_item("alerts", "Alerts", "hero-bell-alert", true),
          tab_item("logs", "Logs", "hero-clipboard-document-list", assigns.has_logs),
          tab_item("snmp_traps", "SNMP Traps", "hero-radio", assigns.has_snmp_traps)
        ],
        &is_nil/1
      )

    %{system: system, network: network, observability: observability}
  end

  defp tab_item(id, label, icon, visible, opts \\ [])
  defp tab_item(_id, _label, _icon, false, _opts), do: nil

  defp tab_item(id, label, icon, true, opts) do
    %{
      id: id,
      label: label,
      icon: icon,
      dom_id: Keyword.get(opts, :dom_id),
      disabled: Keyword.get(opts, :disabled, false),
      spinner: Keyword.get(opts, :spinner, false),
      title: Keyword.get(opts, :title),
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
      dom_id: Keyword.get(opts, :dom_id),
      disabled: false,
      spinner: false,
      title: nil,
      navigate?: true,
      navigate: path
    }
  end

  defp single_navigate_item([%{navigate?: true} = item]), do: item
  defp single_navigate_item(_items), do: nil

  defp availability_title(label, _availability, true), do: "Checking #{availability_subject(label)} availability"

  defp availability_title(label, :unknown, false) do
    "#{String.capitalize(availability_subject(label))} availability was inconclusive; open to retry"
  end

  defp availability_title(label, _availability, false), do: "Open #{String.downcase(label)}"

  defp availability_subject("Interfaces"), do: "interface"
  defp availability_subject(label), do: String.downcase(label)
end
