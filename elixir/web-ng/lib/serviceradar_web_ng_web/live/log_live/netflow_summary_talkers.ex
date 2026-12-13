defmodule ServiceRadarWebNGWeb.LogLive.NetflowSummaryTalkers do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_netflow_bytes: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  def icicle(assigns) do
    ~H"""
    <.ui_panel :if={@view == "talkers"} class="p-0" body_class="p-0">
      <div class="p-3 border-b border-sr-line bg-sr-subtle/30 flex items-center justify-between gap-3">
        <div class="text-xs uppercase tracking-wider text-sr-muted">
          Frequent Talkers Icicle (src → dst → port)
        </div>
        <div class="text-[11px] text-sr-muted">
          Click block to filter · click same depth to zoom out
        </div>
      </div>
      <div class="p-3">
        <div
          id="netflow-talkers-icicle"
          class="w-full h-72"
          phx-hook="NetflowTalkersIcicle"
          phx-update="ignore"
          data-edges={@netflow_sankey_edges_json || "[]"}
        >
          <svg class="w-full h-full" role="img" aria-label="Frequent talkers icicle chart"></svg>
        </div>
      </div>
    </.ui_panel>
    """
  end

  def lists(assigns) do
    ~H"""
    <div :if={@view == "talkers"} class="grid grid-cols-1 gap-3 lg:grid-cols-2">
      <.ui_panel class="p-0" body_class="p-0">
        <div class="p-4 border-b border-sr-line bg-sr-subtle/30 flex items-center justify-between">
          <div class="text-xs uppercase tracking-wider text-sr-muted">Top Talkers</div>
          <div class="flex items-center gap-2">
            <div class="flex items-center gap-1">
              <.ui_button
                patch={
                  Panel.netflow_talker_cidr_patch(
                    @base_path,
                    @query,
                    @limit,
                    Map.put(@patch_opts, :talker_cidr, nil)
                  )
                }
                size="xs"
                variant={if is_nil(@talker_cidr), do: "primary", else: "ghost"}
                class="font-mono"
              >
                Host
              </.ui_button>
              <.ui_button
                patch={
                  Panel.netflow_talker_cidr_patch(
                    @base_path,
                    @query,
                    @limit,
                    Map.put(@patch_opts, :talker_cidr, 24)
                  )
                }
                size="xs"
                variant={if @talker_cidr == 24, do: "primary", else: "ghost"}
                class="font-mono"
              >
                /24
              </.ui_button>
              <.ui_button
                patch={
                  Panel.netflow_talker_cidr_patch(
                    @base_path,
                    @query,
                    @limit,
                    Map.put(@patch_opts, :talker_cidr, 16)
                  )
                }
                size="xs"
                variant={if @talker_cidr == 16, do: "primary", else: "ghost"}
                class="font-mono"
              >
                /16
              </.ui_button>
            </div>
            <.ui_badge variant="ghost" size="xs">{length(@top_talkers)}</.ui_badge>
          </div>
        </div>
        <div class="p-2">
          <div :if={@top_talkers == []} class="px-2 py-6 text-center text-sm text-sr-muted">
            No talker stats for this window.
          </div>
          <div :if={@top_talkers != []} class="space-y-1">
            <%= for row <- @top_talkers do %>
              <div class="flex items-center justify-between gap-3 rounded-lg px-3 py-2 hover:bg-sr-subtle/40">
                <div class="min-w-0">
                  <% ip = Map.get(row, :ip) || "—" %>
                  <.link
                    patch={
                      Panel.netflow_filter_patch(
                        @base_path,
                        @query,
                        @limit,
                        "src_ip",
                        if(is_integer(@talker_cidr),
                          do: Panel.cidr_to_like_prefix(Map.get(row, :ip), @talker_cidr),
                          else: Map.get(row, :ip)
                        ),
                        @patch_opts
                      )
                    }
                    class="text-sm font-mono hover:underline"
                  >
                    {ip}
                  </.link>
                  <div
                    :if={hostname = Map.get(@rdns_map, ip)}
                    class="mt-0.5 text-[11px] text-sr-muted max-w-60 truncate font-mono"
                    title={hostname}
                  >
                    {hostname}
                  </div>
                  <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                    Source
                  </div>
                </div>
                <div class="shrink-0 text-right">
                  <div class="text-sm font-mono">{format_netflow_bytes(Map.get(row, :bytes))}</div>
                  <div class="text-[10px] uppercase tracking-wider text-sr-muted">Bytes</div>
                </div>
              </div>
            <% end %>
          </div>
        </div>
      </.ui_panel>

      <.ui_panel class="p-0" body_class="p-0">
        <div class="p-4 border-b border-sr-line bg-sr-subtle/30 flex items-center justify-between">
          <div class="text-xs uppercase tracking-wider text-sr-muted">Top Ports</div>
          <.ui_badge variant="ghost" size="xs">{length(@top_ports)}</.ui_badge>
        </div>
        <div class="p-2">
          <div :if={@top_ports == []} class="px-2 py-6 text-center text-sm text-sr-muted">
            No port stats for this window.
          </div>
          <div :if={@top_ports != []} class="space-y-1">
            <%= for row <- @top_ports do %>
              <div class="flex items-center justify-between gap-3 rounded-lg px-3 py-2 hover:bg-sr-subtle/40">
                <div class="min-w-0">
                  <div class="flex items-center gap-2">
                    <% service = Panel.netflow_service_label(Map.get(row, :port)) %>
                    <.link
                      patch={
                        Panel.netflow_filter_patch(
                          @base_path,
                          @query,
                          @limit,
                          "dst_port",
                          to_string(Map.get(row, :port)),
                          @patch_opts
                        )
                      }
                      class="text-sm font-mono hover:underline"
                    >
                      {Map.get(row, :port) || "—"}
                    </.link>
                    <.ui_badge
                      :if={service}
                      variant="ghost"
                      size="xs"
                      class="font-mono"
                    >
                      {service}
                    </.ui_badge>
                  </div>
                  <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                    Destination port{if(service, do: " · #{service}", else: "")}
                  </div>
                </div>
                <div class="shrink-0 text-right">
                  <div class="text-sm font-mono">{format_netflow_bytes(Map.get(row, :bytes))}</div>
                  <div class="text-[10px] uppercase tracking-wider text-sr-muted">Bytes</div>
                </div>
              </div>
            <% end %>
          </div>
        </div>
      </.ui_panel>
    </div>
    """
  end
end
