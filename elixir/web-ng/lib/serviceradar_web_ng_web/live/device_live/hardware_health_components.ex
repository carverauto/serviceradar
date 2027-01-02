defmodule ServiceRadarWebNGWeb.DeviceLive.HardwareHealthComponents do
  @moduledoc """
  Observium-parity Device & Server Overview cards, 365-day availability heatmap,
  per-core CPU sparkline grid, stacked memory breakdown bar, hardware resource
  utilization bars, environmental sensors table, and ENTITY-MIB FRU inventory.
  """

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.OpticalHealthLive.Components, as: OpticalComponents

  attr(:device_uid, :string, default: nil)
  attr(:uptime_seconds, :any, default: nil)
  attr(:last_reboot_at, :any, default: nil)
  attr(:cve_summary, :any, default: nil)
  attr(:open_alerts_count, :any, default: nil)

  def overview_summary_strip(assigns) do
    ~H"""
    <div id="device-overview-summary-strip" class="grid grid-cols-1 gap-3 md:grid-cols-3">
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <div class="text-[11px] uppercase tracking-wider text-sr-muted">Uptime &amp; Last Reboot</div>
        <div class="mt-1 text-lg font-semibold font-mono tabular-nums text-sr-ink">
          {format_uptime(@uptime_seconds)}
        </div>
        <div class="mt-0.5 text-xs text-sr-muted font-mono">
          Reboot: {@last_reboot_at || "Unknown"}
        </div>
      </div>

      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <div class="text-[11px] uppercase tracking-wider text-sr-muted">
          {if is_map(@cve_summary) and is_number(@cve_summary[:max_epss_score]),
            do: "Active CVEs, KEV & EPSS",
            else: "Active CVEs & KEV"}
        </div>
        <div
          :if={is_map(@cve_summary)}
          class="mt-1.5 flex flex-wrap items-center gap-1.5 text-xs font-mono"
        >
          <.link
            navigate={vulnerability_assessments_path(@device_uid, "severity:critical")}
            class="rounded border border-rose-500/30 bg-rose-500/15 px-1.5 py-0.5 text-rose-700 hover:bg-rose-500/25 dark:text-rose-300"
            title="Active Critical CVEs (unique CVEs; Explorer lists affected packages)"
          >
            C:{@cve_summary[:critical] || 0}
          </.link>
          <.link
            navigate={vulnerability_assessments_path(@device_uid, "severity:high")}
            class="rounded border border-amber-500/30 bg-amber-500/15 px-1.5 py-0.5 text-amber-700 hover:bg-amber-500/25 dark:text-amber-300"
            title="Active High CVEs (unique CVEs; Explorer lists affected packages)"
          >
            H:{@cve_summary[:high] || 0}
          </.link>
          <.link
            navigate={vulnerability_assessments_path(@device_uid, "severity:medium")}
            class="rounded border border-sky-500/30 bg-sky-500/15 px-1.5 py-0.5 text-sky-700 hover:bg-sky-500/25 dark:text-sky-300"
            title="Active Medium CVEs (unique CVEs; Explorer lists affected packages)"
          >
            M:{@cve_summary[:medium] || 0}
          </.link>
          <.link
            navigate={vulnerability_assessments_path(@device_uid, "severity:low")}
            class="rounded border border-sr-line bg-sr-subtle px-1.5 py-0.5 text-sr-muted hover:text-sr-ink"
            title="Active Low CVEs (unique CVEs; Explorer lists affected packages)"
          >
            L:{@cve_summary[:low] || 0}
          </.link>
          <.link
            :if={(@cve_summary[:kev] || 0) > 0}
            navigate={vulnerability_assessments_path(@device_uid, "kev:true")}
            class="rounded border border-rose-600 bg-rose-600/15 px-1.5 py-0.5 font-semibold text-rose-800 hover:bg-rose-600/25 dark:border-rose-500 dark:bg-rose-600/30 dark:text-rose-100 dark:hover:bg-rose-600/45"
            title="Active CISA KEV CVEs (unique CVEs; Explorer lists affected packages)"
          >
            KEV:{@cve_summary[:kev]}
          </.link>
          <.link
            :if={is_number(@cve_summary[:max_epss_score])}
            navigate={vulnerability_assessments_path(@device_uid, "sort:epss_score:desc")}
            class="rounded border border-amber-500/40 bg-amber-500/15 px-1.5 py-0.5 text-amber-800 hover:bg-amber-500/25 dark:text-amber-200"
            title="Highest EPSS exploit prediction score across active CVEs"
          >
            EPSS {Float.round(@cve_summary[:max_epss_score] * 100.0, 1)}%
          </.link>
        </div>
        <div :if={is_map(@cve_summary)} class="mt-1 text-xs text-sr-muted">
          Active unique CVEs · click to filter assessments
        </div>
        <div :if={not is_map(@cve_summary)} class="mt-1.5 text-xs font-mono text-sr-muted">
          Unavailable
        </div>
      </div>

      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <div class="text-[11px] uppercase tracking-wider text-sr-muted">Open Alerts</div>
        <div class="mt-1 text-lg font-semibold font-mono tabular-nums text-sr-ink">
          {if is_integer(@open_alerts_count), do: @open_alerts_count, else: "Unavailable"}
        </div>
        <div class="mt-0.5 text-xs text-sr-muted">
          Active pending, acknowledged, or escalated
        </div>
      </div>
    </div>
    """
  end

  attr(:heatmap, :map, required: true)

  def availability_heatmap_card(assigns) do
    ~H"""
    <div
      id="device-availability-heatmap"
      class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <div>
          <h3 class="text-sm font-semibold text-sr-ink">365-Day Availability Heatmap</h3>
          <p class="text-xs text-sr-muted">
            Observed uptime:
            <span class="font-mono font-medium text-sr-ink">
              {format_uptime_pct(@heatmap[:aggregate_uptime_pct])}
            </span>
            · Downtime:
            <span class="font-mono text-sr-ink">{format_downtime(
              @heatmap[:total_downtime_seconds] || 0
            )}</span>
            · Covered: <span class="font-mono">{@heatmap[:covered_days] || 0}d</span>
            / Unknown: <span class="font-mono">{@heatmap[:unknown_days] || 0}d</span>
          </p>
        </div>
        <div class="flex items-center gap-1.5 text-[10px] text-sr-muted">
          <span
            class="inline-block h-2.5 w-2.5 rounded-sm bg-sr-subtle border border-sr-line"
            title="No data / unknown"
          />
          <span>No data</span>
          <span class="inline-block h-2.5 w-2.5 rounded-sm bg-rose-500" title="<95%" />
          <span>&lt;95%</span>
          <span class="inline-block h-2.5 w-2.5 rounded-sm bg-amber-400" title="95%+" />
          <span>95%+</span>
          <span class="inline-block h-2.5 w-2.5 rounded-sm bg-emerald-300" title="99%+" />
          <span>99%+</span>
          <span class="inline-block h-2.5 w-2.5 rounded-sm bg-emerald-500" title="99.9%+" />
          <span>99.9%+</span>
          <span class="inline-block h-2.5 w-2.5 rounded-sm bg-emerald-700" title="100%" />
          <span>100%</span>
        </div>
      </div>
      <div class="flex flex-wrap gap-0.5" role="list" aria-label="Daily availability buckets">
        <div
          :for={bucket <- @heatmap[:buckets] || []}
          role="listitem"
          class={["h-2.5 w-2.5 rounded-[2px]", heatmap_band_class(bucket.band)]}
          data-date={bucket.date}
          data-band={bucket.band}
          title={"#{bucket.date}: #{bucket.band} (#{format_uptime_pct(bucket.uptime_pct)})"}
        />
      </div>
    </div>
    """
  end

  attr(:cores, :list, default: [])

  def per_core_cpu_grid(assigns) do
    ~H"""
    <div
      :if={@cores != []}
      id="device-per-core-cpu-grid"
      class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <h3 class="text-sm font-semibold text-sr-ink">Per-Core CPU Utilization</h3>
      <div class="grid grid-cols-2 gap-2 sm:grid-cols-4 lg:grid-cols-8">
        <div
          :for={core <- @cores}
          class="rounded border border-sr-line bg-sr-canvas p-2 space-y-1"
        >
          <div class="flex items-center justify-between text-[10px] font-mono">
            <span class="text-sr-muted">{core.label}</span>
            <span class="text-sr-ink">{core.current_pct}%</span>
          </div>
          <OpticalComponents.sparkline
            points={core.series}
            width={72}
            height={20}
            stroke_class="stroke-sky-400"
            label={"CPU sparkline for #{core.label}"}
          />
        </div>
      </div>
    </div>
    """
  end

  attr(:modules, :list, default: [])

  def per_module_memory_grid(assigns) do
    ~H"""
    <div
      :if={@modules != []}
      id="device-per-module-memory-grid"
      class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <h3 class="text-sm font-semibold text-sr-ink">Per-Module Memory Utilization</h3>
      <div class="grid grid-cols-2 gap-2 sm:grid-cols-4 lg:grid-cols-6">
        <div
          :for={mod <- @modules}
          class="rounded border border-sr-line bg-sr-canvas p-2 space-y-1"
        >
          <div class="flex items-center justify-between gap-2 text-[10px] font-mono">
            <span class="truncate text-sr-muted" title={mod.label}>{mod.label}</span>
            <span class="text-sr-ink">{mod.current_pct}%</span>
          </div>
          <OpticalComponents.sparkline
            points={mod.series}
            width={72}
            height={20}
            stroke_class="stroke-amber-400"
            label={"Memory sparkline for #{mod.label}"}
          />
        </div>
      </div>
    </div>
    """
  end

  attr(:used_pct, :any, default: 0)
  attr(:buffers_pct, :any, default: 0)
  attr(:cached_pct, :any, default: 0)
  attr(:free_pct, :any, default: 0)
  attr(:swap_pct, :any, default: 0)

  def stacked_memory_bar(assigns) do
    ~H"""
    <div
      id="device-stacked-memory-bar"
      class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 space-y-2"
    >
      <h3 class="text-sm font-semibold text-sr-ink">Memory Breakdown</h3>
      <div class="flex h-3 w-full overflow-hidden rounded-full bg-sr-subtle border border-sr-line">
        <div
          class="bg-rose-500 h-full"
          style={"width: #{clamp_pct(@used_pct)}%"}
          title={"Used #{@used_pct}%"}
        />
        <div
          class="bg-amber-400 h-full"
          style={"width: #{clamp_pct(@buffers_pct)}%"}
          title={"Buffers #{@buffers_pct}%"}
        />
        <div
          class="bg-sky-400 h-full"
          style={"width: #{clamp_pct(@cached_pct)}%"}
          title={"Cached #{@cached_pct}%"}
        />
        <div
          class="bg-emerald-500/50 h-full"
          style={"width: #{clamp_pct(@free_pct)}%"}
          title={"Free #{@free_pct}%"}
        />
        <div
          class="bg-purple-500 h-full"
          style={"width: #{clamp_pct(@swap_pct)}%"}
          title={"Swap #{@swap_pct}%"}
        />
      </div>
      <div class="flex flex-wrap gap-x-4 gap-y-1 text-[11px] font-mono text-sr-muted">
        <span class="flex items-center gap-1"><span class="h-2 w-2 rounded-full bg-rose-500" />
        Used {@used_pct}%</span>
        <span class="flex items-center gap-1"><span class="h-2 w-2 rounded-full bg-amber-400" />
        Buffers {@buffers_pct}%</span>
        <span class="flex items-center gap-1"><span class="h-2 w-2 rounded-full bg-sky-400" />
        Cached {@cached_pct}%</span>
        <span class="flex items-center gap-1"><span class="h-2 w-2 rounded-full bg-emerald-500/50" />
        Free {@free_pct}%</span>
        <span class="flex items-center gap-1"><span class="h-2 w-2 rounded-full bg-purple-500" />
        Swap {@swap_pct}%</span>
      </div>
    </div>
    """
  end

  attr(:resources, :list, default: [])
  attr(:sensors, :list, default: [])

  def health_tab_panel(assigns) do
    ~H"""
    <div id="device-health-panel" class="space-y-4">
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4 space-y-3">
        <h3 class="text-sm font-semibold text-sr-ink">Hardware Resources (TCAM / LOU / QoS)</h3>
        <div :if={@resources == []} class="text-xs text-sr-muted">
          No hardware resource utilization reported.
        </div>
        <div :for={res <- @resources} class="space-y-1">
          <div class="flex items-center justify-between text-xs font-mono">
            <span class="text-sr-ink">{res.name}</span>
            <span class="text-sr-muted">{format_resource_usage(res)}</span>
          </div>
          <div class="h-2 w-full overflow-hidden rounded-full bg-sr-subtle border border-sr-line/60">
            <div
              class={["h-full rounded-full", resource_bar_class(res.status)]}
              style={"width: #{clamp_pct(res.utilization_pct)}%"}
            />
          </div>
        </div>
      </div>

      <div class="rounded-sr-panel border border-sr-line bg-sr-surface overflow-hidden">
        <div class="border-b border-sr-line bg-sr-subtle/40 px-4 py-2.5 text-sm font-semibold text-sr-ink">
          Environmental Sensors
        </div>
        <table class={ui_table_class(size: "xs", class: "w-full")}>
          <thead>
            <tr class="border-b border-sr-line text-left text-[11px] uppercase text-sr-muted">
              <th class="px-4 py-2">Sensor</th>
              <th class="px-3 py-2">Class</th>
              <th class="px-3 py-2">Reading</th>
              <th class="px-3 py-2">Status</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line/60 text-xs">
            <tr :if={@sensors == []}>
              <td colspan="4" class="px-4 py-4 text-center text-sr-muted">No sensors reported.</td>
            </tr>
            <tr :for={sensor <- @sensors}>
              <td class="px-4 py-2 text-sr-ink">{sensor.name}</td>
              <td class="px-3 py-2 font-mono text-sr-muted">{sensor.sensor_class}</td>
              <td class="px-3 py-2 font-mono tabular-nums text-sr-ink">
                {sensor.value} {sensor.unit}
              </td>
              <td class="px-3 py-2">
                <span class={[
                  "rounded px-1.5 py-0.5 text-[10px] font-semibold uppercase",
                  OpticalComponents.health_pill_class(sensor.status)
                ]}>
                  {sensor.status}
                </span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr(:entities, :list, default: [])

  def inventory_tab_panel(assigns) do
    ~H"""
    <div
      id="device-hardware-inventory-panel"
      class="rounded-sr-panel border border-sr-line bg-sr-surface overflow-hidden"
    >
      <div class="border-b border-sr-line bg-sr-subtle/40 px-4 py-2.5 text-sm font-semibold text-sr-ink">
        Chassis &amp; FRU Entity Inventory
      </div>
      <table class={ui_table_class(size: "xs", class: "w-full")}>
        <thead>
          <tr class="border-b border-sr-line text-left text-[11px] uppercase text-sr-muted">
            <th class="px-4 py-2">Entity</th>
            <th class="px-3 py-2">Class</th>
            <th class="px-3 py-2">Model</th>
            <th class="px-3 py-2">Serial</th>
            <th class="px-3 py-2">HW / FW</th>
            <th class="px-3 py-2">FRU</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-sr-line/60 text-xs">
          <tr :if={@entities == []}>
            <td colspan="6" class="px-4 py-4 text-center text-sr-muted">
              No ENTITY-MIB inventory reported.
            </td>
          </tr>
          <tr :for={ent <- @entities}>
            <td class="px-4 py-2 font-medium text-sr-ink">{ent.name}</td>
            <td class="px-3 py-2 font-mono text-sr-muted">{ent.entity_class}</td>
            <td class="px-3 py-2 font-mono text-sr-ink">{ent.model_name || "--"}</td>
            <td class="px-3 py-2 font-mono text-sr-muted">{ent.serial_number || "--"}</td>
            <td class="px-3 py-2 font-mono text-sr-muted">
              {ent.hardware_rev || "-"} / {ent.firmware_rev || "-"}
            </td>
            <td class="px-3 py-2 font-mono">{if ent.is_fru, do: "Yes", else: "No"}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp heatmap_band_class("100"), do: "bg-emerald-700"
  defp heatmap_band_class("ge_99_9"), do: "bg-emerald-500"
  defp heatmap_band_class("ge_99"), do: "bg-emerald-300"
  defp heatmap_band_class("ge_95"), do: "bg-amber-400"
  defp heatmap_band_class("lt_95"), do: "bg-rose-500"
  defp heatmap_band_class(_), do: "bg-sr-subtle border border-sr-line/50"

  defp resource_bar_class("alert"), do: "bg-rose-500"
  defp resource_bar_class("warning"), do: "bg-amber-400"
  defp resource_bar_class("ok"), do: "bg-emerald-500"
  defp resource_bar_class(_), do: "bg-sr-muted/40"

  defp format_resource_usage(res) do
    counters =
      "#{format_resource_counter(Map.get(res, :used))}/#{format_resource_counter(Map.get(res, :limit_value))}#{format_resource_unit(Map.get(res, :unit))}"

    case Map.get(res, :utilization_pct) do
      pct when is_number(pct) -> "#{pct}% (#{counters})"
      _ -> "Unavailable (#{counters})"
    end
  end

  defp format_resource_counter(v) when is_number(v), do: to_string(v)
  defp format_resource_counter(_), do: "--"

  defp format_resource_unit(u) when is_binary(u) and u not in ["", "%"], do: " #{u}"
  defp format_resource_unit(_), do: ""

  defp clamp_pct(v) when is_number(v), do: (v * 1.0) |> max(0.0) |> min(100.0) |> Float.round(1)
  defp clamp_pct(_), do: 0.0

  defp format_uptime(secs) when is_integer(secs) and secs >= 0 do
    days = div(secs, 86_400)
    hours = div(rem(secs, 86_400), 3600)
    mins = div(rem(secs, 3600), 60)
    "#{days}d #{hours}h #{mins}m"
  end

  defp format_uptime(_), do: "Unknown"

  defp format_uptime_pct(pct) when is_number(pct), do: "#{Float.round(pct * 1.0, 2)}%"
  defp format_uptime_pct(_), do: "No data"

  defp format_downtime(secs) when is_integer(secs) and secs > 0 do
    mins = div(secs + 59, 60)
    "#{mins}m"
  end

  defp format_downtime(_), do: "0m"

  defp vulnerability_assessments_path(device_uid, filter_clause) do
    parts =
      ["in:endpoint_vulnerability_assessments"] ++
        if(is_binary(device_uid) and String.trim(device_uid) != "",
          do: [~s(device_uid:"#{escape_srql_value(device_uid)}")],
          else: []
        ) ++
        ["status:active", filter_clause]

    "/inventory/software?" <> URI.encode_query(%{"q" => Enum.join(parts, " ")})
  end

  defp escape_srql_value(val) do
    val |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
  end
end
