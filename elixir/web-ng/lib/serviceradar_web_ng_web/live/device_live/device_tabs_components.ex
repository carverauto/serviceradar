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

  def device_tabs(assigns) do
    ~H"""
    <div
      :if={is_map(@device_row)}
      class="sr-ui-tabs sr-ui-tabs-boxed"
    >
      <button
        type="button"
        phx-click="switch_tab"
        phx-value-tab="details"
        class={["sr-ui-tab", @active_tab == "details" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-document-text" class="size-4 mr-1.5" /> Details
      </button>
      <.link
        :if={@configs_tab_visible and is_binary(Map.get(@device_row, "uid"))}
        id="device-configs-tab"
        navigate={~p"/devices/#{@device_row["uid"]}/configs"}
        class="sr-ui-tab"
      >
        <.icon name="hero-wrench-screwdriver" class="size-4 mr-1.5" /> Configs
      </.link>
      <.link
        :if={@power_tab_visible and is_binary(Map.get(@device_row, "uid"))}
        navigate={~p"/devices/#{@device_row["uid"]}/power"}
        class="sr-ui-tab"
      >
        <.icon name="hero-bolt" class="size-4 mr-1.5" /> Power
      </.link>
      <button
        :if={@software_tab_visible}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="software"
        class={["sr-ui-tab", @active_tab == "software" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-cube" class="size-4 mr-1.5" /> Software
      </button>
      <button
        :if={@has_virtualization_guests}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="guests"
        class={["sr-ui-tab", @active_tab == "guests" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-squares-2x2" class="size-4 mr-1.5" /> Guests
      </button>
      <button
        :if={@snmp_visible}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="snmp"
        class={["sr-ui-tab", @active_tab == "snmp" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-cpu-chip" class="size-4 mr-1.5" /> SNMP
      </button>
      <button
        :if={@has_ifaces or @details_loading}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="interfaces"
        disabled={!@has_ifaces}
        title={availability_title("Interfaces", @interface_availability, @details_loading)}
        class={[
          "tab",
          @active_tab == "interfaces" && "sr-ui-tab-active",
          !@has_ifaces && "opacity-60"
        ]}
      >
        <.ui_spinner :if={!@has_ifaces} size="xs" class="mr-1.5" />
        <.icon :if={@has_ifaces} name="hero-server-stack" class="size-4 mr-1.5" /> Interfaces
      </button>
      <button
        :if={@has_flows or @details_loading}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="flows"
        disabled={!@has_flows}
        title={availability_title("Flows", @flow_availability, @details_loading)}
        class={[
          "tab",
          @active_tab == "flows" && "sr-ui-tab-active",
          !@has_flows && "opacity-60"
        ]}
      >
        <.ui_spinner :if={!@has_flows} size="xs" class="mr-1.5" />
        <.icon :if={@has_flows} name="hero-arrows-right-left" class="size-4 mr-1.5" /> Flows
      </button>
      <button
        :if={@has_logs}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="logs"
        class={["sr-ui-tab", @active_tab == "logs" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-clipboard-document-list" class="size-4 mr-1.5" /> Logs
      </button>
      <button
        :if={@has_snmp_traps}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="snmp_traps"
        class={["sr-ui-tab", @active_tab == "snmp_traps" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-radio" class="size-4 mr-1.5" /> SNMP Traps
      </button>
      <button
        :if={@sysmon_presence}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="profiles"
        class={["sr-ui-tab", @active_tab == "profiles" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-cog-6-tooth" class="size-4 mr-1.5" /> Profiles
      </button>
      <button
        :if={@active_fingerprint_tab_visible}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="active-fingerprint"
        class={["sr-ui-tab", @active_tab == "active-fingerprint" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-finger-print" class="size-4 mr-1.5" /> Active Fingerprint
      </button>
      <button
        :if={@process_listeners_tab_visible}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="process-listeners"
        class={["sr-ui-tab", @active_tab == "process-listeners" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-command-line" class="size-4 mr-1.5" /> Process Listeners
      </button>
      <button
        :if={@has_mtr}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="mtr"
        class={["sr-ui-tab", @active_tab == "mtr" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-signal" class="size-4 mr-1.5" /> MTR
      </button>
      <button
        :if={@has_hardware_health}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="health"
        class={["sr-ui-tab", @active_tab == "health" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-heart" class="size-4 mr-1.5" /> Health
      </button>
      <button
        :if={@has_hardware_inventory}
        type="button"
        phx-click="switch_tab"
        phx-value-tab="hardware_inventory"
        class={["sr-ui-tab", @active_tab == "hardware_inventory" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-server" class="size-4 mr-1.5" /> Inventory
      </button>
      <button
        :if={@can_view_l2}
        id="device-tab-l2"
        type="button"
        phx-click="switch_tab"
        phx-value-tab="l2"
        class={["sr-ui-tab", @active_tab == "l2" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-squares-plus" class="size-4 mr-1.5" /> L2 Switching
      </button>
      <button
        :if={@can_view_routing}
        id="device-tab-routing"
        type="button"
        phx-click="switch_tab"
        phx-value-tab="routing"
        class={["sr-ui-tab", @active_tab == "routing" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-globe-alt" class="size-4 mr-1.5" /> Routing
      </button>
      <button
        type="button"
        phx-click="switch_tab"
        phx-value-tab="events"
        class={["sr-ui-tab", @active_tab == "events" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-bolt" class="size-4 mr-1.5" /> Events
      </button>
      <button
        type="button"
        phx-click="switch_tab"
        phx-value-tab="alerts"
        class={["sr-ui-tab", @active_tab == "alerts" && "sr-ui-tab-active"]}
      >
        <.icon name="hero-bell-alert" class="size-4 mr-1.5" /> Alerts
      </button>
    </div>
    """
  end

  defp availability_title(label, _availability, true), do: "Checking #{availability_subject(label)} availability"

  defp availability_title(label, :unknown, false) do
    "#{String.capitalize(availability_subject(label))} availability was inconclusive; open to retry"
  end

  defp availability_title(label, _availability, false), do: "Open #{String.downcase(label)}"

  defp availability_subject("Interfaces"), do: "interface"
  defp availability_subject(label), do: String.downcase(label)
end
