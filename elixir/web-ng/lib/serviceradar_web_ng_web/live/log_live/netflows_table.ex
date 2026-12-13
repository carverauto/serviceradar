defmodule ServiceRadarWebNGWeb.LogLive.NetflowsTable do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_netflow_bytes: 1]

  import ServiceRadarWebNGWeb.LogLive.NetflowDetailsEndpoints,
    only: [netflow_flow_source_badge: 1, netflow_protocol_badge: 1]

  import ServiceRadarWebNGWeb.NetflowLive.Visualize.FlowAccess, only: [flow_source_label: 1]

  alias ServiceRadarWebNGWeb.Components.PrefixTagChips
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  attr(:flows, :list, default: [])
  attr(:rdns_map, :map, default: %{})
  attr(:threat_map, :map, default: %{})
  attr(:base_path, :string, required: true)
  attr(:query, :string, required: true)
  attr(:limit, :integer, required: true)
  attr(:compact?, :boolean, default: false)
  attr(:talker_cidr, :integer, default: nil)
  attr(:compare_mode, :string, default: "off")
  attr(:geo_side, :string, default: "dst")
  attr(:sankey_prefix, :integer, default: 24)
  attr(:stack_mode, :string, default: "ports")
  attr(:graph_mode, :string, default: "stacked")
  attr(:view, :string, default: "overview")
  attr(:timezone, :string, required: true)

  def netflows_table(assigns) do
    ~H"""
    <div class="w-full">
      <% patch_opts =
        Panel.netflow_patch_opts(
          @compact?,
          @talker_cidr,
          @compare_mode,
          @geo_side,
          @sankey_prefix,
          @stack_mode,
          @graph_mode,
          @view
        ) %>
      <table class={
        ui_table_class(
          size: if(@compact?, do: "xs", else: "sm"),
          zebra: true,
          fixed: true,
          class: "w-full"
        )
      }>
        <thead>
          <tr>
            <th class="w-40">Time</th>
            <th>Source</th>
            <th>Destination</th>
            <th class="w-24">Protocol</th>
            <th class="w-20">Version</th>
            <th class="w-32 text-right">Packets/Bytes</th>
            <th class="w-10 text-right"></th>
          </tr>
        </thead>
        <tbody>
          <%= for {flow, idx} <- Enum.with_index(@flows) do %>
            <tr>
              <td class="whitespace-nowrap text-xs font-mono">
                <% timestamp = Map.get(flow, "time") || Map.get(flow, "timestamp") %>
                <.user_time
                  id={"netflow-row-time-#{idx}"}
                  value={timestamp}
                  timezone={@timezone}
                  style={:compact}
                  fallback={timestamp || "—"}
                />
              </td>
              <td class="text-xs align-top">
                <% src_ip = Panel.netflow_addr(flow, :src) %>
                <% src_threat = netflow_threat(@threat_map, src_ip) %>
                <div class="flex items-baseline gap-0.5 min-w-0 font-mono">
                  <% src_port = Panel.netflow_port(flow, :src) %>
                  <span
                    :if={cc = Panel.netflow_country_iso2(flow, :src)}
                    class="shrink-0 text-sm leading-none"
                    title={cc}
                  >
                    {Panel.iso2_flag_emoji(cc)}
                  </span>
                  <.link
                    :if={Panel.netflow_present?(src_ip)}
                    patch={
                      Panel.netflow_filter_patch(
                        @base_path,
                        @query,
                        @limit,
                        "src_ip",
                        src_ip,
                        patch_opts
                      )
                    }
                    class="min-w-0 truncate hover:underline"
                  >
                    {src_ip}
                  </.link>
                  <span :if={not Panel.netflow_present?(src_ip)} class="min-w-0 truncate">{src_ip}</span>
                  <span class="shrink-0">{if src_port, do: ":#{src_port}", else: ""}</span>
                  <.netflow_threat_badge :if={src_threat} threat={src_threat} />
                </div>
                <div
                  :if={hostname = Map.get(@rdns_map, src_ip)}
                  class="mt-0.5 text-[11px] text-sr-muted max-w-60 truncate font-mono"
                  title={hostname}
                >
                  {hostname}
                </div>
                <div
                  :if={asn = Panel.netflow_asn(flow, :src)}
                  class="mt-0.5 text-[11px] text-sr-muted font-mono"
                >
                  AS{asn}
                </div>
                <PrefixTagChips.linked items={
                  Panel.netflow_linked_tag_items(
                    Panel.netflow_prefix_tags(flow, :src),
                    @base_path,
                    @query,
                    @limit,
                    patch_opts
                  )
                } />
              </td>
              <td class="text-xs align-top">
                <% dst_ip = Panel.netflow_addr(flow, :dst) %>
                <% dst_threat = netflow_threat(@threat_map, dst_ip) %>
                <div class="flex flex-col gap-0.5 min-w-0">
                  <div class="flex items-start gap-2 min-w-0">
                    <% dst_port = Panel.netflow_port(flow, :dst) %>
                    <div class="flex items-baseline gap-0.5 min-w-0 font-mono">
                      <span
                        :if={cc = Panel.netflow_country_iso2(flow, :dst)}
                        class="shrink-0 text-sm leading-none"
                        title={cc}
                      >
                        {Panel.iso2_flag_emoji(cc)}
                      </span>
                      <.link
                        :if={Panel.netflow_present?(dst_ip)}
                        patch={
                          Panel.netflow_filter_patch(
                            @base_path,
                            @query,
                            @limit,
                            "dst_ip",
                            dst_ip,
                            patch_opts
                          )
                        }
                        class="min-w-0 truncate hover:underline"
                      >
                        {dst_ip}
                      </.link>
                      <span :if={not Panel.netflow_present?(dst_ip)} class="min-w-0 truncate">
                        {dst_ip}
                      </span>
                      <span class="shrink-0">{if dst_port, do: ":#{dst_port}", else: ""}</span>
                      <.netflow_threat_badge :if={dst_threat} threat={dst_threat} />
                    </div>
                    <div
                      :if={service_label = Panel.netflow_service_label(flow, dst_port)}
                      class="shrink-0"
                    >
                      <.ui_badge variant="ghost" size="xs" class="font-mono">
                        {service_label}
                      </.ui_badge>
                    </div>
                  </div>
                  <div
                    :if={hostname = Map.get(@rdns_map, dst_ip)}
                    class="text-[11px] text-sr-muted max-w-60 truncate font-mono"
                    title={hostname}
                  >
                    {hostname}
                  </div>
                  <PrefixTagChips.linked items={
                    Panel.netflow_linked_tag_items(
                      Panel.netflow_prefix_tags(flow, :dst),
                      @base_path,
                      @query,
                      @limit,
                      patch_opts
                    )
                  } />
                  <div
                    :if={asn = Panel.netflow_asn(flow, :dst)}
                    class="text-[11px] text-sr-muted font-mono"
                  >
                    AS{asn}
                  </div>
                </div>
              </td>
              <td class="whitespace-nowrap text-xs">
                <.netflow_protocol_badge
                  protocol={Panel.netflow_protocol_num(flow)}
                  name={Panel.netflow_protocol_name(flow)}
                />
              </td>
              <td class="whitespace-nowrap text-xs">
                <.netflow_flow_source_badge flow_source={flow_source_label(flow)} />
              </td>
              <td class="whitespace-nowrap text-xs text-right font-mono">
                <div>{Panel.format_netflow_number(Panel.netflow_packets(flow))}</div>
                <div class="text-[10px] text-sr-muted">
                  {format_netflow_bytes(Panel.netflow_bytes(flow))}
                </div>
              </td>
              <td class="whitespace-nowrap text-xs text-right">
                <.ui_dropdown align="end">
                  <:trigger>
                    <.ui_icon_button variant="ghost" size="xs" aria-label="Flow actions">
                      <.icon name="hero-ellipsis-vertical" class="size-4" />
                    </.ui_icon_button>
                  </:trigger>
                  <:item>
                    <.link phx-click="netflow_open" phx-value-idx={idx} class="text-xs">
                      Open details
                    </.link>
                  </:item>
                  <:item>
                    <.link
                      patch={
                        Panel.netflow_filter_patch(
                          @base_path,
                          @query,
                          @limit,
                          "src_ip",
                          Panel.netflow_addr(flow, :src),
                          patch_opts
                        )
                      }
                      class="text-xs"
                    >
                      Filter source
                    </.link>
                  </:item>
                  <:item>
                    <.link
                      patch={
                        Panel.netflow_filter_patch(
                          @base_path,
                          @query,
                          @limit,
                          "dst_ip",
                          Panel.netflow_addr(flow, :dst),
                          patch_opts
                        )
                      }
                      class="text-xs"
                    >
                      Filter destination
                    </.link>
                  </:item>
                  <:item :if={Panel.to_int(Panel.netflow_port(flow, :dst)) > 0}>
                    <.link
                      patch={
                        Panel.netflow_filter_patch(
                          @base_path,
                          @query,
                          @limit,
                          "dst_port",
                          to_string(Panel.netflow_port(flow, :dst)),
                          patch_opts
                        )
                      }
                      class="text-xs"
                    >
                      Filter port
                    </.link>
                  </:item>
                </.ui_dropdown>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>

      <div :if={@flows == []} class="py-12 text-center text-sr-muted">
        No network flows found. Generate some NetFlow data to see it here!
      </div>
    </div>
    """
  end

  attr(:threat, :map, required: true)

  defp netflow_threat_badge(assigns) do
    assigns =
      assigns
      |> assign(:count, Map.get(assigns.threat, :match_count, 0))
      |> assign(:severity, Map.get(assigns.threat, :max_severity, 0))
      |> assign(:sources, Map.get(assigns.threat, :sources, []))

    ~H"""
    <.ui_badge
      size="xs"
      variant={netflow_threat_badge_variant(@severity)}
      class="shrink-0 font-mono"
      title={netflow_threat_title(@count, @severity, @sources)}
    >
      IOC
    </.ui_badge>
    """
  end

  defp netflow_threat(threat_map, ip) when is_map(threat_map) and is_binary(ip) do
    case Map.get(threat_map, String.trim(ip)) do
      %{match_count: count} = threat when is_integer(count) and count > 0 -> threat
      _ -> nil
    end
  end

  defp netflow_threat(_threat_map, _ip), do: nil

  defp netflow_threat_badge_variant(severity) when is_integer(severity) and severity >= 4, do: "error"

  defp netflow_threat_badge_variant(severity) when is_integer(severity) and severity >= 2, do: "warning"

  defp netflow_threat_badge_variant(_severity), do: "info"

  defp netflow_threat_title(count, severity, sources) do
    source_text =
      sources
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 == ""))
      |> case do
        [] -> "unknown source"
        values -> Enum.join(values, ", ")
      end

    "#{count} IOC match#{if count == 1, do: "", else: "es"}; severity #{severity}; #{source_text}"
  end
end
