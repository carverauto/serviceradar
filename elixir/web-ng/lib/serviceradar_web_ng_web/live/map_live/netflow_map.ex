defmodule ServiceRadarWebNGWeb.MapLive.NetflowMap do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.DashboardLive.Data
  alias ServiceRadarWebNGWeb.DashboardLive.Window

  @netflow_map_path "/netflow-map"

  @impl true
  def mount(params, _session, socket) do
    window = Window.resolve(params["window"], "netflow")

    socket =
      socket
      |> assign(:page_title, "NetFlow Map")
      |> assign(:current_path, @netflow_map_path)
      |> assign(:netflow_window, window.value)
      |> assign_netflow_map(empty_netflow_map())

    socket =
      if connected?(socket) do
        scope = socket.assigns.current_scope

        start_async(socket, :netflow_map_load, fn ->
          Data.load_netflow_map(scope, window: window)
        end)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_async(:netflow_map_load, {:ok, map_assigns}, socket) do
    {:noreply, assign_netflow_map(socket, map_assigns)}
  end

  def handle_async(:netflow_map_load, {:exit, _reason}, socket) do
    {:noreply, assign_netflow_map(socket, failed_netflow_map())}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      page_title={@page_title}
      shell={:operations}
      hide_breadcrumb
    >
      <div class="sr-netflow-map-app" data-testid="netflow-map-page">
        <header class="sr-netflow-map-topbar">
          <.link navigate={~p"/dashboard"} class="sr-netflow-map-back" aria-label="Back to dashboard">
            <.icon name="hero-arrow-left" class="size-5" />
          </.link>
          <div class="sr-netflow-map-heading">
            <strong>NetFlow Map</strong>
            <span>{@traffic_links_window_label}</span>
          </div>
          <div class="sr-netflow-map-stats">
            <.netflow_stat :for={stat <- @map_stats} label={stat.label} value={stat.value} />
          </div>
        </header>

        <main class="sr-netflow-map-stage">
          <p
            :if={@mtr_overlays_error}
            id="netflow-map-mtr-overlay-unavailable"
            role="status"
            class="sr-ops-map-notice p-3 text-sm text-sr-muted"
          >
            {@mtr_overlays_error}
          </p>
          <div class="sr-ops-map-shell sr-netflow-map-shell is-netflow-view">
            <div class="sr-ops-map-controls">
              <ul class="sr-ops-map-legend" aria-label="NetFlow map legend">
                <li><span class="bg-[#3ecf87]"></span>Network cluster</li>
                <li><span class="bg-[#5bde9b]"></span>Private/public flow</li>
                <li><span class="bg-sky-500"></span>Attributed flow</li>
                <li><span class="bg-rose-500"></span>AlienVault IOC match</li>
                <li><span class="bg-violet-400"></span>Busy flow</li>
                <li><span class="bg-orange-400"></span>High volume flow</li>
                <li><span class="bg-[#8fa39a]/60"></span>External-only flow</li>
              </ul>
            </div>

            <canvas
              id="netflow-fullscreen-map"
              phx-hook="OperationsTrafficMap"
              class="sr-ops-traffic-canvas"
              data-map-view="netflow"
              data-topology-links={@topology_links_json}
              data-links={@traffic_links_json}
              data-mtr-overlays={@mtr_overlays_json}
              aria-label="NetFlow traffic map"
            />
            <svg
              id="netflow-fullscreen-map-world"
              phx-update="ignore"
              class="sr-ops-world-map-background"
              preserveAspectRatio="xMidYMid meet"
              aria-hidden="true"
            />
            <svg
              id="netflow-fullscreen-map-overlay"
              phx-update="ignore"
              class="sr-ops-traffic-overlay"
              preserveAspectRatio="xMidYMid meet"
              aria-hidden="true"
            />
            <div
              id="netflow-fullscreen-map-controls"
              phx-update="ignore"
              class="sr-ops-map-interaction-controls"
            />

            <div
              :if={netflow_map_empty?(@traffic_links)}
              class="sr-ops-map-empty"
              data-testid="netflow-map-empty"
            >
              <p>{@map_empty_title}</p>
              <span>{@map_empty_detail}</span>
            </div>
          </div>
        </main>
      </div>
    </Layouts.app>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)

  defp netflow_stat(assigns) do
    ~H"""
    <div class="sr-netflow-map-stat">
      <span>{@label}</span>
      <strong>{@value}</strong>
    </div>
    """
  end

  defp assign_netflow_map(socket, map_assigns) do
    Enum.reduce(map_assigns, socket, fn {key, value}, acc ->
      assign(acc, key, value)
    end)
  end

  defp empty_netflow_map do
    empty = Data.empty()

    %{
      netflow_state: :loading,
      map_stats: empty.map_stats,
      traffic_links_window_label: empty.traffic_links_window_label,
      topology_links: empty.topology_links,
      topology_links_json: empty.topology_links_json,
      traffic_links: empty.traffic_links,
      traffic_links_json: empty.traffic_links_json,
      mtr_overlays: empty.mtr_overlays,
      mtr_overlays_json: empty.mtr_overlays_json,
      mtr_overlays_error: empty.mtr_overlays_error,
      map_empty_title: empty.map_empty_title,
      map_empty_detail: empty.map_empty_detail
    }
  end

  defp failed_netflow_map do
    Map.merge(empty_netflow_map(), %{
      netflow_state: :error,
      traffic_links: [],
      traffic_links_json: "[]",
      topology_links: [],
      topology_links_json: "[]",
      mtr_overlays: [],
      mtr_overlays_json: "[]",
      map_empty_title: "Unable to load NetFlow map",
      map_empty_detail: "Select a time window to retry the query."
    })
  end

  defp netflow_map_empty?(traffic_links) do
    links = List.wrap(traffic_links)
    links == [] or not Enum.any?(links, &geo_mapped_link?/1)
  end

  defp geo_mapped_link?(link) when is_map(link) do
    Map.get(link, :geo_mapped, Map.get(link, "geo_mapped", false)) == true
  end

  defp geo_mapped_link?(_), do: false
end
