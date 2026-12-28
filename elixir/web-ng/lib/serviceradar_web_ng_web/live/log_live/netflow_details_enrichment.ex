defmodule ServiceRadarWebNGWeb.LogLive.NetflowDetailsEnrichment do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_netflow_bytes: 1]
  import ServiceRadarWebNGWeb.NetflowLive.Visualize.AsnLookup, only: [asn_rir_hint: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  def panel(assigns) do
    ~H"""
    <.ui_panel class="min-h-0 min-w-0 max-h-full overflow-y-auto lg:col-span-1">
      <div>
        <div class="text-xs font-medium uppercase tracking-wider text-sr-muted">
          Security and Enrichment
        </div>

        <div class="mt-3 space-y-4 text-xs leading-relaxed">
          <div>
            <div class="flex items-center justify-between gap-2">
              <div class="font-semibold">Process attribution</div>
              <.ui_badge :if={is_map(@attribution)} size="xs" variant="success">
                attributed
              </.ui_badge>
            </div>
            <%= if is_map(@attribution) do %>
              <div class="mt-1 text-sr-muted">
                Process:
                <span class="font-mono">
                  {Panel.netflow_attribution_process_label(@attribution)}
                </span>
              </div>
              <div class="mt-1 text-sr-muted">
                Agent:
                <span class="font-mono">
                  {Panel.display_text(Panel.netflow_attribution_agent_id(@flow))}
                </span>
                <span
                  :if={partition = Panel.netflow_attribution_partition(@flow)}
                  class="ml-2 font-mono text-sr-muted"
                >
                  ({partition})
                </span>
              </div>
              <div
                :if={uid = Panel.netflow_attribution_uid(@attribution)}
                class="mt-1 text-sr-muted"
              >
                UID: <span class="font-mono">{uid}</span>
              </div>
              <div
                :if={container_id = Panel.netflow_attribution_container_id(@attribution)}
                class="mt-1 text-sr-muted"
              >
                Container: <span class="font-mono break-all">{container_id}</span>
              </div>
              <div class="mt-1 text-sr-muted">
                Workload:
                <span class="font-mono">
                  {Panel.display_text(Panel.netflow_attribution_workload_label(@attribution))}
                </span>
              </div>
              <div
                :if={cmdline = Panel.netflow_attribution_cmdline(@attribution)}
                class="mt-1 text-sr-muted"
              >
                Command: <span class="font-mono break-all">{cmdline}</span>
              </div>
              <div
                :if={public_endpoint = Panel.netflow_attribution_public_endpoint_label(@attribution)}
                class="mt-1 text-sr-muted"
              >
                Public endpoint: <span class="font-mono break-all">{public_endpoint}</span>
              </div>
              <div class="mt-2 flex flex-wrap gap-2">
                <.ui_button href={Panel.attributed_flow_path(@flow)} variant="ghost" size="xs">
                  <.icon name="hero-cpu-chip" class="size-3.5" /> Attributed Flow
                </.ui_button>
              </div>
            <% else %>
              <div class="mt-1 text-sr-muted">
                <.ui_badge size="xs" variant="ghost">no match</.ui_badge>
                <span class="ml-2">No process context is attached to this flow row.</span>
              </div>
            <% end %>
          </div>

          <div>
            <div class="font-semibold">GeoIP / ASN</div>
            <.netflow_geoip_asn_line side="Source" geo={Map.get(@context, :src_geo)} />
            <.netflow_geoip_asn_line side="Dest" geo={Map.get(@context, :dst_geo)} />
          </div>

          <div>
            <div class="font-semibold">Threat intel</div>
            <div class="mt-1 text-sr-muted">
              Source: <span class="font-mono">{@src_ip}</span>
              <%= if match = Map.get(@context, :src_threat) do %>
                <.ui_badge size="xs" variant="warning" class="ml-2">match</.ui_badge>
                <span class="ml-2 font-mono">
                  {match.match_count} indicators
                </span>
              <% else %>
                <.ui_badge size="xs" variant="ghost" class="ml-2">none</.ui_badge>
              <% end %>
            </div>
            <div class="mt-1 text-sr-muted">
              Dest: <span class="font-mono">{@dst_ip}</span>
              <%= if match = Map.get(@context, :dst_threat) do %>
                <.ui_badge size="xs" variant="warning" class="ml-2">match</.ui_badge>
                <span class="ml-2 font-mono">
                  {match.match_count} indicators
                </span>
              <% else %>
                <.ui_badge size="xs" variant="ghost" class="ml-2">none</.ui_badge>
              <% end %>
            </div>
          </div>

          <div>
            <div class="font-semibold">Port scan</div>
            <%= if scan = Map.get(@context, :src_port_scan) do %>
              <div class="mt-1 text-sr-muted">
                <.ui_badge size="xs" variant="error">flagged</.ui_badge>
                <span class="ml-2 font-mono">{scan.unique_ports} unique ports</span>
              </div>
            <% else %>
              <div class="mt-1 text-sr-muted">
                <.ui_badge size="xs" variant="ghost">not flagged</.ui_badge>
              </div>
            <% end %>
          </div>

          <div :if={anomaly = Map.get(@context, :dst_port_anomaly)}>
            <div class="font-semibold">Port anomaly</div>
            <div class="mt-1 text-sr-muted">
              <.ui_badge size="xs" variant="error">anomalous</.ui_badge>
              <span class="ml-2 font-mono">
                {format_netflow_bytes(anomaly.current_bytes)} vs baseline {format_netflow_bytes(
                  anomaly.baseline_bytes
                )}
              </span>
            </div>
          </div>

          <div>
            <div class="font-semibold">ipinfo.io/lite</div>
            <%= if info = Map.get(@context, :src_ipinfo) do %>
              <div class="mt-1 text-sr-muted">
                Source:
                <span class="font-mono">
                  {Enum.join(
                    Enum.filter([info.city, info.region, info.country_code], &(&1 && &1 != "")),
                    ", "
                  )}
                  <%= if is_integer(info.as_number) and info.as_number > 0 do %>
                    <button
                      type="button"
                      phx-click="netflow_lookup_asn"
                      phx-value-asn={info.as_number}
                      phx-value-rir-hint={asn_rir_hint(info.country_code)}
                      class={[
                        "ml-2 font-mono underline decoration-dotted underline-offset-2 hover:text-sr-brand",
                        Map.get(@arin_lookup || %{}, :asn) == info.as_number && "text-sr-brand"
                      ]}
                    >
                      AS{info.as_number}
                    </button>
                  <% end %>
                  <%= if is_binary(info.as_name) and info.as_name != "" do %>
                    <span class="ml-2 text-sr-muted">{info.as_name}</span>
                  <% end %>
                </span>
              </div>
            <% else %>
              <div class="mt-1 text-sr-muted">
                Source: <span class="text-sr-muted">n/a</span>
              </div>
            <% end %>

            <%= if info = Map.get(@context, :dst_ipinfo) do %>
              <div class="mt-1 text-sr-muted">
                Dest:
                <span class="font-mono">
                  {Enum.join(
                    Enum.filter([info.city, info.region, info.country_code], &(&1 && &1 != "")),
                    ", "
                  )}
                  <%= if is_integer(info.as_number) and info.as_number > 0 do %>
                    <button
                      type="button"
                      phx-click="netflow_lookup_asn"
                      phx-value-asn={info.as_number}
                      phx-value-rir-hint={asn_rir_hint(info.country_code)}
                      class={[
                        "ml-2 font-mono underline decoration-dotted underline-offset-2 hover:text-sr-brand",
                        Map.get(@arin_lookup || %{}, :asn) == info.as_number && "text-sr-brand"
                      ]}
                    >
                      AS{info.as_number}
                    </button>
                  <% end %>
                  <%= if is_binary(info.as_name) and info.as_name != "" do %>
                    <span class="ml-2 text-sr-muted">{info.as_name}</span>
                  <% end %>
                </span>
              </div>
            <% else %>
              <div class="mt-1 text-sr-muted">
                Dest: <span class="text-sr-muted">n/a</span>
              </div>
            <% end %>
          </div>

          <div>
            <div class="font-semibold">ASN WHOIS / RDAP lookup</div>
            <div class="mt-1 text-sr-muted">
              Click any AS number above to load RIR WHOIS / RDAP details (ARIN, RIPE, APNIC, LACNIC, AFRINIC).
            </div>
            <%= if is_binary(Map.get(@arin_lookup || %{}, :error)) and Map.get(@arin_lookup || %{}, :error) != "" do %>
              <div class="mt-1 text-rose-600 dark:text-rose-400">{Map.get(@arin_lookup, :error)}</div>
            <% end %>
            <%= if data = Map.get(@arin_lookup || %{}, :data) do %>
              <div class="mt-2 rounded-lg border border-sr-line bg-sr-subtle/30 p-2 text-[11px] font-mono space-y-1">
                <div class="flex items-center justify-between gap-2">
                  <div>
                    {Map.get(data, :handle)} {if is_binary(Map.get(data, :name)),
                      do: "- #{Map.get(data, :name)}",
                      else: ""}
                  </div>
                  <.ui_badge
                    :if={is_binary(Map.get(data, :source)) and Map.get(data, :source) != ""}
                    size="xs"
                    variant="outline"
                  >
                    {Map.get(data, :source)}
                  </.ui_badge>
                </div>
                <div :if={is_binary(Map.get(data, :org_name)) and Map.get(data, :org_name) != ""}>
                  org: {Map.get(data, :org_name)}
                  <span :if={
                    is_binary(Map.get(data, :org_handle)) and Map.get(data, :org_handle) != ""
                  }>
                    ({Map.get(data, :org_handle)})
                  </span>
                </div>
                <div :if={is_binary(Map.get(data, :country)) and Map.get(data, :country) != ""}>
                  country: {Map.get(data, :country)}
                </div>
                <div :if={is_binary(Map.get(data, :range)) and Map.get(data, :range) != ""}>
                  range: {Map.get(data, :range)}
                </div>
                <div :if={
                  is_binary(Map.get(data, :registration_date)) and
                    Map.get(data, :registration_date) != ""
                }>
                  registered: {Map.get(data, :registration_date)}
                </div>
                <div :if={
                  is_binary(Map.get(data, :update_date)) and Map.get(data, :update_date) != ""
                }>
                  updated: {Map.get(data, :update_date)}
                </div>
                <div :if={is_binary(Map.get(data, :comment)) and Map.get(data, :comment) != ""}>
                  comment: {Map.get(data, :comment)}
                </div>
                <div :if={is_binary(Map.get(data, :rdap_ref)) and Map.get(data, :rdap_ref) != ""}>
                  rdap:
                  <a
                    href={Map.get(data, :rdap_ref)}
                    target="_blank"
                    rel="noopener noreferrer"
                    class="text-sr-brand hover:underline"
                  >
                    {Map.get(data, :rdap_ref)}
                  </a>
                </div>
                <div :if={is_binary(Map.get(data, :ref)) and Map.get(data, :ref) != ""}>
                  whois:
                  <a
                    href={Map.get(data, :ref)}
                    target="_blank"
                    rel="noopener noreferrer"
                    class="text-sr-brand hover:underline"
                  >
                    {Map.get(data, :ref)}
                  </a>
                </div>
              </div>
            <% end %>
          </div>

          <div>
            <div class="font-semibold">rDNS</div>
            <%= if rdns = Map.get(@context, :src_rdns) do %>
              <div class="mt-1 text-sr-muted">
                Source:
                <span class="font-mono">
                  <%= if rdns.status == "ok" and is_binary(rdns.hostname) and rdns.hostname != "" do %>
                    {rdns.hostname}
                  <% else %>
                    <span class="text-sr-muted">n/a</span>
                  <% end %>
                </span>
              </div>
            <% else %>
              <div class="mt-1 text-sr-muted">
                Source: <span class="text-sr-muted">n/a</span>
              </div>
            <% end %>

            <%= if rdns = Map.get(@context, :dst_rdns) do %>
              <div class="mt-1 text-sr-muted">
                Dest:
                <span class="font-mono">
                  <%= if rdns.status == "ok" and is_binary(rdns.hostname) and rdns.hostname != "" do %>
                    {rdns.hostname}
                  <% else %>
                    <span class="text-sr-muted">n/a</span>
                  <% end %>
                </span>
              </div>
            <% else %>
              <div class="mt-1 text-sr-muted">
                Dest: <span class="text-sr-muted">n/a</span>
              </div>
            <% end %>
          </div>

          <% as_path = Panel.netflow_bgp_as_path(@flow) %>
          <% bgp_communities = Panel.netflow_bgp_communities(@flow) %>
          <%= if as_path || bgp_communities do %>
            <div class="pt-3 border-t border-sr-line mt-3">
              <div class="font-semibold">BGP Routing</div>

              <%= if as_path do %>
                <div class="mt-2">
                  <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                    AS Path ({length(as_path)} hops)
                  </div>
                  <div class="mt-1 font-mono text-xs text-sr-ink/90 break-all">
                    {Panel.format_bgp_as_path(as_path)}
                  </div>
                </div>
              <% end %>

              <%= if bgp_communities do %>
                <div class="mt-2">
                  <div class="text-[10px] uppercase tracking-wider text-sr-muted">
                    BGP Communities
                  </div>
                  <div class="mt-1 flex flex-wrap gap-1">
                    <%= for community <- bgp_communities do %>
                      <.ui_badge size="sm" variant="outline" class="font-mono">
                        {Panel.format_bgp_community(community)}
                      </.ui_badge>
                    <% end %>
                  </div>
                </div>
              <% end %>
            </div>
          <% end %>
        </div>
      </div>
    </.ui_panel>
    """
  end

  attr(:side, :string, required: true)
  attr(:geo, :any, default: nil)

  defp netflow_geoip_asn_line(assigns) do
    geo = assigns.geo

    assigns =
      assigns
      |> assign(:country_iso2, if(geo, do: geo.country_iso2))
      |> assign(:flag, Panel.country_flag_emoji(if(geo, do: geo.country_iso2)))
      |> assign(:loc, geo_loc_string(geo))
      |> assign(:asn, geo_asn_string(geo))
      |> assign(:as_org, if(geo, do: geo.as_org))

    ~H"""
    <div class="mt-1 text-sr-muted">
      {@side}:
      <%= if @geo do %>
        <span class="font-mono">
          <%= if is_binary(@country_iso2) and @country_iso2 != "" do %>
            <.ui_badge size="xs" variant="ghost" class="font-mono">{@country_iso2}</.ui_badge>
            <span :if={is_binary(@flag)} class="ml-1">{@flag}</span>
          <% end %>

          <%= if is_binary(@loc) and @loc != "" do %>
            <span class="ml-2">{@loc}</span>
          <% end %>

          <%= if is_binary(@asn) and @asn != "" do %>
            <span class="ml-2">{@asn}</span>
          <% end %>

          <%= if is_binary(@as_org) and @as_org != "" do %>
            <span class="ml-2 text-sr-muted">{@as_org}</span>
          <% end %>
        </span>
      <% else %>
        <span class="text-sr-muted">n/a</span>
      <% end %>
    </div>
    """
  end

  defp geo_loc_string(nil), do: nil

  defp geo_loc_string(geo) do
    [geo.city, geo.region, geo.country_name]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join(", ")
    |> case do
      "" -> nil
      s -> s
    end
  end

  defp geo_asn_string(nil), do: nil

  defp geo_asn_string(geo) do
    case geo.asn do
      n when is_integer(n) and n > 0 -> "AS#{n}"
      _ -> nil
    end
  end
end
