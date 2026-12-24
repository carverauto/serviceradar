defmodule ServiceRadarWebNGWeb.LogLive.NetflowDetailsEndpoints do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_netflow_bytes: 1]
  import ServiceRadarWebNGWeb.NetflowLive.Visualize.FlowAccess, only: [flow_source_label: 1]

  alias ServiceRadarWebNGWeb.Components.PrefixTagChips
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  def panel(assigns) do
    ~H"""
    <.ui_panel
      class="min-h-0 min-w-0 max-h-full overflow-y-auto lg:col-span-2"
      body_class="!p-0"
    >
      <div class="divide-y divide-sr-line">
        <div class="p-4">
          <div class="text-xs font-medium uppercase tracking-wider text-sr-muted">
            Endpoints
          </div>
          <div class="mt-2 grid grid-cols-1 gap-3 md:grid-cols-2">
            <div class="min-w-0 rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
              <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                Source
              </div>
              <div class="mt-1 break-all font-mono text-sm leading-snug text-sr-ink">
                {@src_ip}{if @src_port, do: ":#{@src_port}", else: ""}
              </div>
              <div :if={@src_cc} class="mt-1 text-xs text-sr-muted">
                <span class="mr-1">{Panel.country_flag_emoji(@src_cc)}</span>
                <span class="font-mono">{@src_cc}</span>
                <span :if={geo = Map.get(@context, :src_geo)} class="ml-2">
                  <%= if is_binary(geo.country_name) and geo.country_name != "" do %>
                    {geo.country_name}
                  <% end %>
                </span>
              </div>
              <div
                :if={is_binary(@src_provider) and @src_provider != ""}
                class="mt-1 text-xs text-sr-muted"
              >
                Provider: <span class="font-mono">{@src_provider}</span>
              </div>
              <PrefixTagChips.static
                tags={@src_prefix_tags}
                wrapper_class="mt-1 flex flex-wrap gap-1"
              />
              <div class="mt-2 flex flex-wrap gap-2">
                <.ui_button
                  size="xs"
                  variant="ghost"
                  phx-click="netflow_modal_filter"
                  phx-value-field="src_ip"
                  phx-value-filter={@src_ip}
                >
                  Filter src
                </.ui_button>
              </div>
            </div>

            <div class="min-w-0 rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
              <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                Destination
              </div>
              <div class="mt-1 break-all font-mono text-sm leading-snug text-sr-ink">
                {@dst_ip}{if @dst_port, do: ":#{@dst_port}", else: ""}
              </div>
              <div :if={@dst_cc} class="mt-1 text-xs text-sr-muted">
                <span class="mr-1">{Panel.country_flag_emoji(@dst_cc)}</span>
                <span class="font-mono">{@dst_cc}</span>
                <span :if={geo = Map.get(@context, :dst_geo)} class="ml-2">
                  <%= if is_binary(geo.country_name) and geo.country_name != "" do %>
                    {geo.country_name}
                  <% end %>
                </span>
              </div>
              <div :if={@service_label} class="mt-1 text-xs text-sr-muted">
                Service: <span class="font-mono">{@service_label}</span>
              </div>
              <div
                :if={is_binary(@dst_provider) and @dst_provider != ""}
                class="mt-1 text-xs text-sr-muted"
              >
                Provider: <span class="font-mono">{@dst_provider}</span>
              </div>
              <PrefixTagChips.static
                tags={@dst_prefix_tags}
                wrapper_class="mt-1 flex flex-wrap gap-1"
              />
              <div class="mt-2 flex flex-wrap gap-2">
                <.ui_button
                  size="xs"
                  variant="ghost"
                  phx-click="netflow_modal_filter"
                  phx-value-field="dst_ip"
                  phx-value-filter={@dst_ip}
                >
                  Filter dst
                </.ui_button>
                <.ui_button
                  :if={@dst_port}
                  size="xs"
                  variant="ghost"
                  phx-click="netflow_modal_filter"
                  phx-value-field="dst_port"
                  phx-value-filter={to_string(@dst_port)}
                >
                  Filter port
                </.ui_button>
              </div>
            </div>
          </div>
        </div>

        <div class="p-4">
          <div class="text-xs uppercase tracking-wider text-sr-muted">Traffic</div>
          <div class="mt-2 grid grid-cols-1 sm:grid-cols-2 gap-3">
            <div class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
              <div class="text-[10px] uppercase tracking-wider text-sr-muted">Flow</div>
              <div class="mt-1 flex flex-wrap items-center gap-2">
                <.netflow_protocol_badge
                  protocol={Panel.netflow_protocol_num(@flow)}
                  name={Panel.netflow_protocol_name(@flow)}
                />
                <.netflow_flow_source_badge flow_source={flow_source_label(@flow)} />
              </div>
              <div
                :if={is_binary(@direction_label) and @direction_label != ""}
                class="mt-1 text-[11px] text-sr-muted"
              >
                direction: <span class="font-mono">{@direction_label}</span>
              </div>
            </div>
            <div class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
              <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                Volume
              </div>
              <div class="mt-1 flex items-center gap-4">
                <div>
                  <div class="text-[10px] text-sr-muted">Packets</div>
                  <div class="font-mono text-sm">
                    {Panel.format_netflow_number(Panel.netflow_packets(@flow))}
                  </div>
                </div>
                <div>
                  <div class="text-[10px] text-sr-muted">Bytes</div>
                  <div class="font-mono text-sm">
                    {format_netflow_bytes(Panel.netflow_bytes(@flow))}
                  </div>
                </div>
              </div>
            </div>
          </div>

          <div
            :if={Panel.netflow_protocol_num(@flow) |> Panel.to_int() == 6}
            class="mt-3 rounded border border-sr-line bg-sr-surface/60 p-2"
          >
            <% flag_set = MapSet.new(Enum.map(@tcp_flags_labels, &String.upcase(to_string(&1)))) %>
            <div class="text-[10px] uppercase tracking-wide text-sr-muted">
              TCP Flags
            </div>
            <div class="mt-1 flex flex-wrap gap-1">
              <%= for flag <- ["CWR", "ECE", "URG", "ACK", "PSH", "RST", "SYN", "FIN"] do %>
                <% active = MapSet.member?(flag_set, flag) %>
                <span class="sr-ui-tooltip sr-ui-tooltip-top" data-tip={Panel.tcp_flag_tooltip(flag)}>
                  <span class={[
                    "inline-flex h-5 min-w-6 items-center justify-center rounded border px-1 text-[10px] font-mono cursor-help",
                    if(active,
                      do: "border-sr-brand bg-sr-brand/15 text-sr-brand",
                      else: "border-sr-line text-sr-muted"
                    )
                  ]}>
                    {flag}
                  </span>
                </span>
              <% end %>
            </div>
            <div
              :if={not is_nil(@tcp_flags_raw) and @tcp_flags_labels == []}
              class="mt-1 text-[10px] text-sr-muted"
            >
              raw mask: <span class="font-mono">{@tcp_flags_raw}</span>
            </div>
          </div>
        </div>

        <div class="p-4">
          <div class="text-xs uppercase tracking-wider text-sr-muted">Map</div>
          <%= if @mapbox && @mapbox.enabled &&
                      is_binary(Map.get(@mapbox, :access_token)) &&
                      String.trim(Map.get(@mapbox, :access_token)) != "" do %>
            <div class="mt-2 rounded-lg overflow-hidden border border-sr-line bg-sr-subtle/30">
              <div
                id={Panel.netflow_map_dom_id(@flow)}
                class="h-64 w-full"
                phx-hook="MapboxFlowMap"
                phx-update="ignore"
                data-enabled="true"
                data-access-token={Map.get(@mapbox, :access_token) || ""}
                data-style-light={
                  Map.get(@mapbox, :style_light) || "mapbox://styles/mapbox/light-v11"
                }
                data-style-dark={Map.get(@mapbox, :style_dark) || "mapbox://styles/mapbox/dark-v11"}
                data-markers={Jason.encode!(@map_markers)}
              >
              </div>
            </div>
            <div class="mt-1 text-xs text-sr-muted">
              <%= if @map_markers != [] do %>
                Tip: click markers for details.
              <% else %>
                No GeoIP coordinates available for this flow yet (showing default map).
              <% end %>
            </div>
          <% else %>
            <div class="mt-2 text-sm text-sr-muted">
              Mapbox is disabled or missing an access token.
            </div>
          <% end %>
        </div>
      </div>
    </.ui_panel>
    """
  end

  attr(:protocol, :any, default: nil)
  attr(:name, :any, default: nil)

  def netflow_protocol_badge(assigns) do
    protocol = assigns.protocol
    name = assigns.name
    protocol_num = Panel.to_int(protocol)

    {label, variant} = netflow_protocol_label_variant(protocol_num, protocol, name)

    assigns = assign(assigns, label: label, variant: variant)

    ~H"""
    <.ui_badge variant={@variant}>{@label}</.ui_badge>
    """
  end

  defp netflow_protocol_label_variant(6, _protocol, _name), do: {"TCP", "success"}
  defp netflow_protocol_label_variant(17, _protocol, _name), do: {"UDP", "info"}
  defp netflow_protocol_label_variant(1, _protocol, _name), do: {"ICMP", "ghost"}

  defp netflow_protocol_label_variant(_protocol_num, protocol, name) do
    label =
      cond do
        is_binary(name) and name != "" -> String.upcase(name)
        is_binary(protocol) and protocol != "" -> protocol
        true -> "Unknown"
      end

    {label, "ghost"}
  end

  def netflow_flow_source_badge(assigns) do
    {label, variant} =
      case assigns.flow_source do
        "sFlow" <> _ = label -> {label, "primary"}
        "NetFlow v5" -> {"NetFlow v5", "warning"}
        "NetFlow v9" -> {"NetFlow v9", "info"}
        "IPFIX" -> {"IPFIX", "success"}
        nil -> {"Unknown", "ghost"}
        other -> {other, "ghost"}
      end

    assigns = assign(assigns, label: label, variant: variant)

    ~H"""
    <.ui_badge variant={@variant}>{@label}</.ui_badge>
    """
  end
end
