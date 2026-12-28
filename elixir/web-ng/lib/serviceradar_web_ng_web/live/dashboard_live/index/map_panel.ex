defmodule ServiceRadarWebNGWeb.DashboardLive.Index.MapPanel do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DashboardLive.Index.Common
  alias ServiceRadarWebNGWeb.DashboardLive.Window
  alias ServiceRadarWebNGWeb.DashboardLive.WindowRefresh

  attr(:map_view, :string, default: "netflow")
  attr(:dashboard_package_instances, :list, default: [])
  attr(:window_requests, :map, default: %{})
  attr(:netflow_window, :string, default: "last_15m")
  attr(:window_errors, :map, default: %{})
  attr(:mtr_overlays_error, :string, default: nil)
  attr(:traffic_links_window_label, :string, default: "")
  attr(:topology_links_json, :string, default: "[]")
  attr(:traffic_links_json, :string, default: "[]")
  attr(:mtr_overlays_json, :string, default: "[]")
  attr(:topology_links, :list, default: [])
  attr(:traffic_links, :list, default: [])
  attr(:netflow_state, :atom, default: :loading)
  attr(:map_stats, :list, default: [])

  def render(assigns) do
    ~H"""
    <Common.panel title={map_panel_title(@map_view)} class="sr-ops-map-panel">
      <:actions>
        <select
          id="traffic-map-view-select"
          name="map_view"
          phx-hook="DashboardMapViewSelect"
          class="sr-ops-select"
          aria-label="Dashboard map view"
        >
          <option
            value="netflow"
            selected={@map_view == "netflow"}
          >
            NetFlow Map
          </option>
          <option
            :for={instance <- @dashboard_package_instances}
            value={"dashboard:#{instance.route_slug}"}
            selected={@map_view == "dashboard:#{instance.route_slug}"}
          >
            {instance.name}
          </option>
        </select>
        <select
          :if={@map_view == "netflow"}
          id="dashboard-netflow-window"
          phx-hook="DashboardWindowSelect"
          data-window-kind="netflow"
          aria-busy={to_string(WindowRefresh.busy?(@window_requests, "netflow"))}
          data-window={@netflow_window}
          class="sr-ops-select"
          aria-label="NetFlow map time window"
        >
          <option
            :for={{value, label} <- Window.options()}
            value={value}
            selected={value == @netflow_window}
          >
            {label}
          </option>
        </select>
        <.link href={map_fullscreen_path(@map_view, @netflow_window)} class="sr-ops-button">
          Full Screen
        </.link>
      </:actions>

      <p
        :if={@window_errors["netflow"]}
        role="alert"
        class="sr-ops-map-notice p-3 text-sm text-sr-muted"
      >
        {@window_errors["netflow"]}
      </p>

      <p
        :if={@map_view == "netflow" && @mtr_overlays_error}
        id="dashboard-mtr-overlay-unavailable"
        role="status"
        class="sr-ops-map-notice p-3 text-sm text-sr-muted"
      >
        {@mtr_overlays_error}
      </p>

      <div class={[
        "sr-ops-map-shell",
        @map_view == "netflow" && "is-netflow-view"
      ]}>
        <div :if={@map_view == "netflow"} class="sr-ops-map-controls">
          <ul class="sr-ops-map-legend" aria-label="NetFlow map legend">
            <li><span class="bg-[#3ecf87]"></span>Network cluster</li>
            <li><span class="bg-[#5bde9b]"></span>Private/public flow</li>
            <li><span class="bg-sky-500"></span>Attributed flow</li>
            <li><span class="bg-rose-500"></span>AlienVault IOC match</li>
            <li><span class="bg-violet-400"></span>Busy flow</li>
            <li><span class="bg-orange-400"></span>High volume flow</li>
            <li><span class="bg-[#8fa39a]/60"></span>External-only flow</li>
          </ul>
          <span class="sr-ops-map-window">{@traffic_links_window_label}</span>
        </div>

        <canvas
          :if={@map_view == "netflow"}
          id="ops-traffic-map"
          phx-hook="OperationsTrafficMap"
          class="sr-ops-traffic-canvas"
          data-map-view={@map_view}
          data-topology-links={@topology_links_json}
          data-links={@traffic_links_json}
          data-mtr-overlays={@mtr_overlays_json}
          aria-label="Network traffic map"
        />
        <div :if={@map_view != "netflow"} class="sr-ops-map-empty">
          <p>{map_panel_title(@map_view)}</p>
          <span>Open the full-screen dashboard package view to interact with this map.</span>
        </div>
        <svg
          id="ops-traffic-map-world"
          phx-update="ignore"
          class="sr-ops-world-map-background"
          preserveAspectRatio="xMidYMid meet"
          aria-hidden="true"
        />
        <svg
          id="ops-traffic-map-overlay"
          phx-update="ignore"
          class="sr-ops-traffic-overlay"
          preserveAspectRatio="xMidYMid meet"
          aria-hidden="true"
        />
        <div
          id="ops-traffic-map-interaction-controls"
          phx-update="ignore"
          class="sr-ops-map-interaction-controls"
        />

        <div
          :if={@map_view == "netflow" and map_empty?(@map_view, @topology_links, @traffic_links)}
          class="sr-ops-map-empty"
          data-testid="traffic-map-empty"
        >
          <p>{map_empty_title(@map_view, @netflow_state, @traffic_links)}</p>
          <span>{map_empty_detail(@map_view, @netflow_state, @traffic_links)}</span>
        </div>
      </div>

      <div :if={@map_view == "netflow"} class="sr-ops-map-stats">
        <Common.small_stat
          :for={stat <- @map_stats}
          label={stat.label}
          value={stat.value}
          href={Map.get(stat, :href)}
          aria_label={Map.get(stat, :aria_label)}
        />
      </div>
    </Common.panel>
    """
  end

  defp map_panel_title("dashboard:" <> _route_slug), do: "Dashboard Map"
  defp map_panel_title(_), do: "NetFlow Map"

  defp map_fullscreen_path("dashboard:" <> route_slug, _window), do: ~p"/dashboards/#{route_slug}"
  defp map_fullscreen_path(_, window), do: ~p"/netflow-map?#{%{window: window}}"

  defp map_empty?("netflow", _topology_links, traffic_links) do
    links = List.wrap(traffic_links)
    links == [] or not Enum.any?(links, &geo_mapped_link?/1)
  end

  defp map_empty?(_map_view, topology_links, traffic_links), do: topology_links == [] and traffic_links == []

  defp geo_mapped_link?(link) when is_map(link) do
    Map.get(link, :geo_mapped, Map.get(link, "geo_mapped", false)) == true
  end

  defp geo_mapped_link?(_), do: false

  defp map_empty_title("netflow", :error, _traffic_links), do: "Unable to load NetFlow map"
  defp map_empty_title("netflow", :unconfigured, _traffic_links), do: "NetFlow collector not configured"
  defp map_empty_title("netflow", :configured_empty, _traffic_links), do: "Awaiting observed NetFlow summaries"

  defp map_empty_title("netflow", _state, traffic_links) do
    if unmapped_netflow_links?(traffic_links) do
      "Flows are not mapped yet"
    else
      "No NetFlow paths"
    end
  end

  defp map_empty_title(_map_view, :configured_empty, _traffic_links), do: "Awaiting observed NetFlow summaries"

  defp map_empty_title(_map_view, :unconfigured, _traffic_links), do: "NetFlow collector not configured"
  defp map_empty_title(_map_view, _state, _traffic_links), do: "No topology or flow data"

  defp map_empty_detail("netflow", :error, _traffic_links), do: "Select a time window to retry the query."

  defp map_empty_detail("netflow", :unconfigured, _traffic_links),
    do: "Configure a NetFlow, IPFIX, or sFlow collector to enable this map."

  defp map_empty_detail("netflow", :configured_empty, _traffic_links),
    do: "Collector configuration exists, but no recent flow summaries were found."

  defp map_empty_detail("netflow", _state, traffic_links) do
    if unmapped_netflow_links?(traffic_links) do
      "Recent conversations need coordinates on both ends. Enable GeoIP, add Local CIDR map anchors, or wait for ipinfo/GeoLite enrichment."
    else
      "No recent NetFlow conversations were found in the map window."
    end
  end

  defp map_empty_detail(_map_view, :configured_empty, _traffic_links),
    do: "Collector configuration exists, but no recent flow summaries were found."

  defp map_empty_detail(_map_view, :unconfigured, _traffic_links),
    do: "Install a NetFlow, IPFIX, or sFlow collector to animate traffic."

  defp map_empty_detail(_map_view, _state, _traffic_links), do: "No synthetic traffic animation is shown."

  defp unmapped_netflow_links?(traffic_links) do
    links = List.wrap(traffic_links)
    links != [] and not Enum.any?(links, &geo_mapped_link?/1)
  end
end
