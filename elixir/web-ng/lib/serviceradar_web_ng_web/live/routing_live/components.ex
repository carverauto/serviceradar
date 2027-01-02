defmodule ServiceRadarWebNGWeb.RoutingLive.Components do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  attr :page, :integer, required: true
  attr :has_next_page, :boolean, required: true
  attr :row_count, :integer, required: true

  def pagination_bar(assigns) do
    ~H"""
    <div id="routing-pagination" class="flex items-center justify-between text-xs text-sr-muted">
      <span>Page {@page} · Showing {@row_count} row(s)</span>
      <div class="flex items-center gap-2">
        <button
          :if={@page > 1}
          id="routing-prev-page"
          type="button"
          phx-click="paginate"
          phx-value-page={@page - 1}
          class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
        >
          Previous
        </button>
        <button
          :if={@has_next_page}
          id="routing-next-page"
          type="button"
          phx-click="paginate"
          phx-value-page={@page + 1}
          class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
        >
          Next
        </button>
      </div>
    </div>
    """
  end

  attr :peers, :any, required: true
  attr :sparklines, :map, required: true

  def bgp_table(assigns) do
    ~H"""
    <div
      id="routing-bgp-panel"
      class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
    >
      <table class="min-w-full divide-y divide-sr-line text-sm">
        <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
          <tr>
            <th class="px-4 py-3">Device</th>
            <th class="px-4 py-3">VRF</th>
            <th class="px-4 py-3">Peer IP</th>
            <th class="px-4 py-3">Remote ASN</th>
            <th class="px-4 py-3">State</th>
            <th class="px-4 py-3">Source</th>
            <th class="px-4 py-3">Address Families</th>
            <th class="px-4 py-3">Prefixes Rx/Tx</th>
            <th class="px-4 py-3">Updates &amp; Activity</th>
            <th class="px-4 py-3">Uptime</th>
          </tr>
        </thead>
        <tbody
          id="routing-bgp-rows"
          phx-update="stream"
          class="divide-y divide-sr-line text-sr-ink"
        >
          <tr id="routing-bgp-empty" class="hidden only:table-row">
            <td colspan="10" class="px-4 py-8 text-center text-sr-muted">
              No BGP peers observed yet.
            </td>
          </tr>
          <tr :for={{dom_id, peer} <- @peers} id={dom_id} class="hover:bg-sr-line/20 transition">
            <td class="px-4 py-3 font-mono text-xs">{peer.device_uid}</td>
            <td class="px-4 py-3">{peer.vrf}</td>
            <td class="px-4 py-3 font-mono text-xs">{peer.peer_ip}</td>
            <td class="px-4 py-3 font-mono text-xs">AS{peer.remote_asn || "-"}</td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                state_badge_class(peer.state)
              ]}>
                {peer.state}
              </span>
            </td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium uppercase",
                source_badge_class(peer.source)
              ]}>
                {peer.source}
              </span>
            </td>
            <td class="px-4 py-3">
              <div class="flex flex-wrap gap-1">
                <span
                  :for={label <- address_family_labels(peer.address_families)}
                  class="rounded border border-sr-line bg-sr-line/20 px-1.5 py-0.5 font-mono text-[11px]"
                >
                  {label}
                </span>
                <span
                  :if={address_family_labels(peer.address_families) == []}
                  class="text-xs text-sr-muted"
                >
                  -
                </span>
              </div>
            </td>
            <td class="px-4 py-3 font-mono text-xs">
              {peer.prefixes_received} / {peer.prefixes_advertised}
            </td>
            <td class="px-4 py-3">
              <div class="flex items-center gap-2">
                <span class="font-mono text-xs">{peer.updates_in} / {peer.updates_out}</span>
                <% lines =
                  directional_sparklines(
                    Map.get(@sparklines, {peer.device_uid, peer.vrf, peer.peer_ip})
                  ) %>
                <svg
                  :if={lines}
                  viewBox="0 0 60 20"
                  class="h-5 w-16"
                  aria-label="BGP inbound and outbound update sparkline"
                >
                  <polyline
                    :if={lines.in}
                    fill="none"
                    class="text-sr-brand"
                    stroke="currentColor"
                    stroke-width="1.5"
                    points={lines.in}
                  />
                  <polyline
                    :if={lines.out}
                    fill="none"
                    class="text-emerald-600"
                    stroke="currentColor"
                    stroke-width="1.5"
                    stroke-dasharray="2 1.5"
                    points={lines.out}
                  />
                </svg>
              </div>
            </td>
            <td class="px-4 py-3 text-sr-muted">{format_uptime(peer.uptime_seconds)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :adjacencies, :any, required: true

  def igp_table(assigns) do
    ~H"""
    <div
      id="routing-igp-panel"
      class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
    >
      <table class="min-w-full divide-y divide-sr-line text-sm">
        <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
          <tr>
            <th class="px-4 py-3">Device</th>
            <th class="px-4 py-3">Protocol</th>
            <th class="px-4 py-3">Level / Area</th>
            <th class="px-4 py-3">Interface</th>
            <th class="px-4 py-3">Neighbor</th>
            <th class="px-4 py-3">State</th>
            <th class="px-4 py-3">Uptime</th>
          </tr>
        </thead>
        <tbody
          id="routing-igp-rows"
          phx-update="stream"
          class="divide-y divide-sr-line text-sr-ink"
        >
          <tr id="routing-igp-empty" class="hidden only:table-row">
            <td colspan="7" class="px-4 py-8 text-center text-sr-muted">
              No IS-IS or OSPF adjacencies observed yet.
            </td>
          </tr>
          <tr :for={{dom_id, adj} <- @adjacencies} id={dom_id} class="hover:bg-sr-line/20 transition">
            <td class="px-4 py-3 font-mono text-xs">{adj.device_uid}</td>
            <td class="px-4 py-3 uppercase font-medium">{adj.protocol}</td>
            <td class="px-4 py-3">{adj.level_or_area}</td>
            <td class="px-4 py-3 font-mono text-xs">{adj.interface_name}</td>
            <td class="px-4 py-3 font-mono text-xs">{adj.neighbor_ip || adj.neighbor_id}</td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                state_badge_class(adj.state)
              ]}>
                {adj.state}
              </span>
            </td>
            <td class="px-4 py-3 text-sr-muted">{format_uptime(adj.uptime_seconds)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :sessions, :any, required: true
  attr :flapping_only, :boolean, required: true
  attr :summary, :map, default: nil
  attr :error, :string, default: nil

  def bfd_table(assigns) do
    ~H"""
    <div id="routing-bfd-panel" class="space-y-4">
      <div
        :if={@error}
        id="bfd-unavailable-alert"
        role="alert"
        class="rounded-sr-control border border-rose-500/40 bg-rose-500/10 p-4 text-sm text-rose-700"
      >
        {@error}
      </div>

      <div :if={@summary && is_nil(@error)} id="bfd-health-summary" class="grid gap-4 md:grid-cols-2">
        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4 space-y-3">
          <h2 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
            Device / OS BFD Health Breakdown
          </h2>
          <div :if={@summary.by_os == []} class="text-xs text-sr-muted">
            No BFD sessions collected yet.
          </div>
          <div :for={row <- @summary.by_os} class="flex items-center justify-between text-xs">
            <span class="font-medium text-sr-ink">{row.os_name}</span>
            <div class="flex items-center gap-2 font-mono">
              <span class="text-emerald-700">{row.up} up</span>
              <span class="text-rose-700">{row.down} down</span>
              <span :if={row.flapping > 0} class="text-amber-700">{row.flapping} flapping</span>
            </div>
          </div>
        </div>

        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4 space-y-3">
          <h2 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
            Multi-Period Session State (1h / 24h / 7d)
          </h2>
          <div :for={period <- @summary.periods} class="space-y-1 text-xs">
            <div class="flex items-center justify-between">
              <span class="font-mono font-medium text-sr-ink">{period.period}</span>
              <span class="text-sr-muted">
                {period.up} up · {period.down} down · {period.flaps} flap(s)
              </span>
            </div>
            <div class={[
              "h-2 w-full overflow-hidden rounded-full",
              if(period.up + period.down > 0, do: "bg-rose-500/30", else: "bg-sr-line/40")
            ]}>
              <div class="h-full bg-emerald-500" style={"width: #{period_up_pct(period)}%"} />
            </div>
          </div>
        </div>
      </div>

      <div class="flex items-center justify-end">
        <button
          id="bfd-flapping-filter"
          type="button"
          phx-click="toggle_flapping"
          class={[
            "rounded-sr-control border px-3 py-1.5 text-xs font-medium transition",
            @flapping_only && "border-rose-500/40 bg-rose-500/15 text-rose-700",
            !@flapping_only && "border-sr-line bg-sr-surface text-sr-muted hover:text-sr-ink"
          ]}
        >
          {if(@flapping_only, do: "Showing Flapping Only", else: "Filter Flapping Sessions")}
        </button>
      </div>
      <div
        :if={is_nil(@error)}
        class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
      >
        <table class="min-w-full divide-y divide-sr-line text-sm">
          <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
            <tr>
              <th class="px-4 py-3">Device</th>
              <th class="px-4 py-3">Local IP</th>
              <th class="px-4 py-3">Remote IP</th>
              <th class="px-4 py-3">Interface</th>
              <th class="px-4 py-3">State</th>
              <th class="px-4 py-3">Flaps (1h / 24h)</th>
              <th class="px-4 py-3">Timeline (1h / 24h / 7d)</th>
              <th class="px-4 py-3">Health</th>
            </tr>
          </thead>
          <tbody
            id="routing-bfd-rows"
            phx-update="stream"
            class="divide-y divide-sr-line text-sr-ink"
          >
            <tr id="routing-bfd-empty" class="hidden only:table-row">
              <td colspan="8" class="px-4 py-8 text-center text-sr-muted">
                No BFD sessions match the current filter.
              </td>
            </tr>
            <tr :for={{dom_id, sess} <- @sessions} id={dom_id} class="hover:bg-sr-line/20 transition">
              <td class="px-4 py-3 font-mono text-xs">{sess.device_uid}</td>
              <td class="px-4 py-3 font-mono text-xs">
                {non_blank_or_dash(Map.get(sess, :local_ip))}
              </td>
              <td class="px-4 py-3 font-mono text-xs">{sess.remote_ip}</td>
              <td class="px-4 py-3 font-mono text-xs">{sess.interface_name}</td>
              <td class="px-4 py-3">
                <span class={[
                  "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                  state_badge_class(sess.state)
                ]}>
                  {sess.state}
                </span>
              </td>
              <td class="px-4 py-3 font-mono text-xs">{sess.flaps_1h} / {sess.flaps_24h}</td>
              <td class="px-4 py-3">
                <div class="flex flex-col gap-1 min-w-[160px]">
                  <div
                    :for={period <- Map.get(sess, :timeline, [])}
                    class="flex items-center gap-2 text-[11px] font-mono"
                  >
                    <span class="w-6 text-sr-muted">{period.period}</span>
                    <div class={[
                      "h-1.5 flex-1 overflow-hidden rounded-full",
                      if(period.up + period.down > 0, do: "bg-rose-500/30", else: "bg-sr-line/40")
                    ]}>
                      <div class="h-full bg-emerald-500" style={"width: #{period_up_pct(period)}%"} />
                    </div>
                    <span class="text-sr-muted">{period.up}/{period.down} ({period.flaps}f)</span>
                  </div>
                </div>
              </td>
              <td class="px-4 py-3">
                <span
                  :if={sess.is_flapping}
                  class="inline-flex items-center rounded-full border border-rose-500/40 bg-rose-500/15 px-2 py-0.5 text-xs font-medium text-rose-700"
                >
                  Flapping
                </span>
                <span :if={!sess.is_flapping} class="text-xs text-sr-muted">Stable</span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :services, :any, required: true

  def l2vpn_table(assigns) do
    ~H"""
    <div
      id="routing-l2vpn-panel"
      class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
    >
      <table class="min-w-full divide-y divide-sr-line text-sm">
        <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
          <tr>
            <th class="px-4 py-3">Device</th>
            <th class="px-4 py-3">Type</th>
            <th class="px-4 py-3">Service Name</th>
            <th class="px-4 py-3">State</th>
            <th class="px-4 py-3">PE Count</th>
            <th class="px-4 py-3">Attachment Circuits</th>
            <th class="px-4 py-3">MAC FDB Utilization</th>
          </tr>
        </thead>
        <tbody
          id="routing-l2vpn-rows"
          phx-update="stream"
          class="divide-y divide-sr-line text-sr-ink"
        >
          <tr id="routing-l2vpn-empty" class="hidden only:table-row">
            <td colspan="7" class="px-4 py-8 text-center text-sr-muted">
              No L2VPN or VRF services observed yet.
            </td>
          </tr>
          <tr :for={{dom_id, svc} <- @services} id={dom_id} class="hover:bg-sr-line/20 transition">
            <td class="px-4 py-3 font-mono text-xs">{svc.device_uid}</td>
            <td class="px-4 py-3 uppercase font-medium">{svc.service_type}</td>
            <td class="px-4 py-3 font-medium">{svc.service_name}</td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                state_badge_class(svc.oper_state)
              ]}>
                {svc.oper_state}
              </span>
            </td>
            <td class="px-4 py-3 font-mono text-xs">{svc.pe_count}</td>
            <td class="px-4 py-3">
              <div class="flex flex-wrap gap-1">
                <span
                  :for={ac <- svc.attachment_circuits || []}
                  class="rounded border border-sr-line bg-sr-line/20 px-1.5 py-0.5 font-mono text-[11px]"
                >
                  {ac["interface_name"] || ac[:interface_name] || ac["peer_ip"] || ac[:peer_ip] ||
                    "circuit"}
                </span>
                <span :if={(svc.attachment_circuits || []) == []} class="text-xs text-sr-muted">-</span>
              </div>
            </td>
            <td class="px-4 py-3">
              <div class="flex items-center gap-2">
                <span class="font-mono text-xs">
                  {svc.mac_fdb_count}{if(svc.mac_fdb_limit, do: " / #{svc.mac_fdb_limit}", else: "")}
                </span>
                <span :if={svc.mac_fdb_utilization_pct} class="text-xs text-sr-muted">
                  ({svc.mac_fdb_utilization_pct}%)
                </span>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp source_badge_class("bmp"), do: "bg-emerald-500/15 text-emerald-700 border-emerald-500/30"
  defp source_badge_class("gnmi"), do: "bg-sky-500/15 text-sky-700 border-sky-500/30"
  defp source_badge_class(_), do: "bg-amber-500/15 text-amber-700 border-amber-500/30"

  defp state_badge_class(state) when state in ["established", "up", "full"],
    do: "bg-emerald-500/15 text-emerald-700 border-emerald-500/30"

  defp state_badge_class(state) when state in ["down", "failed", "admindown", "failing"],
    do: "bg-rose-500/15 text-rose-700 border-rose-500/30"

  defp state_badge_class(_), do: "bg-amber-500/15 text-amber-700 border-amber-500/30"

  defp format_uptime(seconds) when is_integer(seconds) and seconds >= 0 do
    days = div(seconds, 86_400)
    hours = div(rem(seconds, 86_400), 3_600)
    mins = div(rem(seconds, 3_600), 60)

    cond do
      days > 0 -> "#{days}d #{hours}h"
      hours > 0 -> "#{hours}h #{mins}m"
      true -> "#{mins}m"
    end
  end

  defp format_uptime(_), do: "-"

  defp address_family_labels(af) when is_map(af) and map_size(af) > 0 do
    af
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map(fn
      {k, %{"prefixes" => n}} -> "#{k} (#{n})"
      {k, %{prefixes: n}} -> "#{k} (#{n})"
      {k, n} when is_integer(n) -> "#{k} (#{n})"
      {k, _} -> to_string(k)
    end)
  end

  defp address_family_labels(_), do: []

  defp directional_sparklines(%{in: in_vals, out: out_vals}) when is_list(in_vals) and is_list(out_vals) do
    all =
      if(length(in_vals) >= 2, do: in_vals, else: []) ++
        if(length(out_vals) >= 2, do: out_vals, else: [])

    if all == [] do
      nil
    else
      denom =
        case Enum.max(all) do
          m when m > 0 -> m
          _ -> 1.0
        end

      %{
        in: sparkline_points(in_vals, denom),
        out: sparkline_points(out_vals, denom)
      }
    end
  end

  defp directional_sparklines(_), do: nil

  defp sparkline_points(values, denom) when is_list(values) and length(values) >= 2 do
    step = 56.0 / max(length(values) - 1, 1)

    values
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {val, idx} ->
      x = Float.round(2.0 + idx * step, 1)
      y = Float.round(18.0 - val / denom * 14.0, 1)
      "#{x},#{y}"
    end)
  end

  defp sparkline_points(_, _), do: nil

  defp non_blank_or_dash(val) when is_binary(val) and val != "", do: val
  defp non_blank_or_dash(_), do: "-"

  defp period_up_pct(%{up: up, down: down}) when up + down > 0 do
    Float.round(up / (up + down) * 100.0, 1)
  end

  defp period_up_pct(_), do: 0.0
end
