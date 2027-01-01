defmodule ServiceRadarWebNGWeb.RoutingLive.Index do
  @moduledoc """
  Fleet-wide Control Plane Routing observability LiveView (`/routing`, `/routing/:tab`).

  Tabs:
  - `bgp`   — Unified BGP Peering Monitor (`bmp > gnmi > snmp` source badge, address families, update sparklines)
  - `igp`   — IS-IS, OSPF, and OSPFv3 neighbor adjacencies
  - `bfd`   — BFD Session Monitor with device/OS health breakdown, flapping alerts, and multi-period state graphs
  - `l2vpn` — VPLS, VPWS, SPBM, and VRF transport inventory with attachment circuits and MAC FDB utilization
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Routing.Queries
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.RoutingLive.Components

  @valid_tabs ~w(bgp igp bfd l2vpn)
  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    authorized? = RBAC.can?(socket.assigns[:current_scope], "observability.events.view")

    {:ok,
     socket
     |> assign(:page_title, "Routing Control Plane")
     |> assign(:active_tab, "bgp")
     |> assign(:flapping_only, false)
     |> assign(:page, 1)
     |> assign(:has_next_page, false)
     |> assign(:row_count, 0)
     |> assign(:bgp_sparklines, %{})
     |> assign(:bfd_error, nil)
     |> assign(
       :bfd_summary,
       %{totals: %{total: 0, up: 0, down: 0, flapping: 0}, by_os: [], periods: []}
     )
     |> assign(:authorized?, authorized?)
     |> stream(:bgp_peers, [])
     |> stream(:igp_adjacencies, [])
     |> stream(:bfd_sessions, [])
     |> stream(:l2vpn_services, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @valid_tabs, do: params["tab"], else: "bgp"
    flapping_only = params["flapping"] in ["true", "1"]
    page = parse_page(params["page"])

    socket =
      socket
      |> assign(:active_tab, tab)
      |> assign(:flapping_only, flapping_only)
      |> assign(:page, page)
      |> maybe_load_tab(tab, flapping_only, page)

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_flapping", _params, socket) do
    next = !socket.assigns.flapping_only
    {:noreply, push_patch(socket, to: ~p"/routing/bfd?flapping=#{next}&page=1")}
  end

  def handle_event("paginate", %{"page" => raw_page}, socket) do
    page = parse_page(raw_page)
    tab = socket.assigns.active_tab

    path =
      if tab == "bfd" and socket.assigns.flapping_only do
        ~p"/routing/bfd?flapping=true&page=#{page}"
      else
        ~p"/routing/#{tab}?page=#{page}"
      end

    {:noreply, push_patch(socket, to: path)}
  end

  defp maybe_load_tab(socket, tab, flapping_only, page) do
    if connected?(socket) and socket.assigns.authorized? do
      safe_load(socket, tab, flapping_only, page)
    else
      socket
    end
  end

  defp safe_load(socket, "bgp", _flapping_only, page) do
    offset = (page - 1) * @page_size
    rows = Queries.list_bgp_peers(%{limit: @page_size + 1, offset: offset})
    {page_rows, has_next?} = split_page(rows)
    sparklines = Queries.bgp_update_sparklines(page_rows)

    socket
    |> assign(:bgp_sparklines, sparklines)
    |> assign(:row_count, length(page_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:bgp_peers, page_rows, reset: true)
  end

  defp safe_load(socket, "igp", _flapping_only, page) do
    offset = (page - 1) * @page_size
    rows = Queries.list_igp_adjacencies(%{limit: @page_size + 1, offset: offset})
    {page_rows, has_next?} = split_page(rows)

    socket
    |> assign(:row_count, length(page_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:igp_adjacencies, page_rows, reset: true)
  end

  defp safe_load(socket, "bfd", flapping_only, page) do
    offset = (page - 1) * @page_size
    base = %{limit: @page_size + 1, offset: offset}
    summary_filters = if flapping_only, do: %{flapping: true}, else: %{}
    filters = Map.merge(base, summary_filters)

    with {:ok, rows} <- Queries.list_bfd_sessions(filters),
         {page_rows, has_next?} = split_page(rows),
         {:ok, timelines} <- Queries.bfd_session_timelines(page_rows),
         {:ok, summary} <- Queries.bfd_health_summary(summary_filters) do
      empty = Queries.empty_bfd_periods()

      enriched_rows =
        Enum.map(page_rows, fn sess ->
          Map.put(sess, :timeline, Map.get(timelines, Queries.bfd_session_key(sess), empty))
        end)

      socket
      |> assign(:bfd_error, nil)
      |> assign(:bfd_summary, summary)
      |> assign(:row_count, length(enriched_rows))
      |> assign(:has_next_page, has_next?)
      |> stream(:bfd_sessions, enriched_rows, reset: true)
    else
      {:error, _reason} ->
        socket
        |> assign(:bfd_error, "BFD telemetry backend is temporarily unavailable.")
        |> assign(:bfd_summary, nil)
        |> assign(:row_count, 0)
        |> assign(:has_next_page, false)
        |> stream(:bfd_sessions, [], reset: true)
    end
  end

  defp safe_load(socket, "l2vpn", _flapping_only, page) do
    offset = (page - 1) * @page_size
    rows = Queries.list_l2vpn_services(%{limit: @page_size + 1, offset: offset})
    {page_rows, has_next?} = split_page(rows)

    socket
    |> assign(:row_count, length(page_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:l2vpn_services, page_rows, reset: true)
  end

  defp split_page(rows) do
    if length(rows) > @page_size do
      {Enum.take(rows, @page_size), true}
    else
      {rows, false}
    end
  end

  defp parse_page(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(n) when is_integer(n) and n > 0, do: n
  defp parse_page(_), do: 1

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="routing-control-plane" class="space-y-6">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">
              Routing Control Plane
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Unified BGP peering (BMP &gt; gNMI &gt; SNMP), IS-IS/OSPF adjacencies, BFD flap monitoring, and L2VPN/VRF inventory.
            </p>
          </div>
          <nav
            id="routing-tabs"
            class="flex items-center gap-1 rounded-sr-control border border-sr-line bg-sr-surface p-1"
          >
            <.link
              :for={
                {tab, label} <- [
                  {"bgp", "BGP"},
                  {"igp", "IS-IS & OSPF"},
                  {"bfd", "BFD"},
                  {"l2vpn", "L2VPN & VRF"}
                ]
              }
              id={"routing-tab-#{tab}"}
              patch={~p"/routing/#{tab}"}
              class={[
                "rounded-sr-control px-3 py-1.5 text-sm font-medium transition",
                @active_tab == tab && "bg-sr-brand text-white shadow-sr-button",
                @active_tab != tab && "text-sr-muted hover:text-sr-ink"
              ]}
            >
              {label}
            </.link>
          </nav>
        </div>

        <%= if not @authorized? do %>
          <div
            id="routing-unauthorized"
            class="rounded-sr-control border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            Permission <code>observability.events.view</code>
            is required to view routing control-plane telemetry.
          </div>
        <% else %>
          <%= case @active_tab do %>
            <% "bgp" -> %>
              <Components.bgp_table
                peers={@streams.bgp_peers}
                sparklines={@bgp_sparklines}
              />
            <% "igp" -> %>
              <Components.igp_table adjacencies={@streams.igp_adjacencies} />
            <% "bfd" -> %>
              <Components.bfd_table
                sessions={@streams.bfd_sessions}
                flapping_only={@flapping_only}
                summary={@bfd_summary}
                error={@bfd_error}
              />
            <% "l2vpn" -> %>
              <Components.l2vpn_table services={@streams.l2vpn_services} />
          <% end %>

          <Components.pagination_bar
            page={@page}
            has_next_page={@has_next_page}
            row_count={@row_count}
          />
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
