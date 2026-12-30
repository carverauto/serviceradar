defmodule ServiceRadarWebNGWeb.VirtualizationLive.Index do
  @moduledoc """
  Dedicated Virtualization Explorer (`/inventory/virtualization`) covering all
  seven `virtualization_*` SRQL entities with CPU/memory/storage KPI and chart
  summaries derived from returned rows, host/cluster drilldowns into guests,
  and shared `SRQL.ResultViewer` + `SRQL.ResultDetailModal` rendering.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.SRQL.DomainExplorer

  @base_path "/inventory/virtualization"
  @default_entity "virtualization_guests"

  @tabs [
    %{id: "virtualization_clusters", label: "Clusters"},
    %{id: "virtualization_hosts", label: "Hosts"},
    %{id: "virtualization_guests", label: "Guests / VMs"},
    %{id: "virtualization_datastores", label: "Datastores"},
    %{id: "virtualization_host_disks", label: "Host Disks"},
    %{id: "virtualization_network_interfaces", label: "Network Interfaces"},
    %{id: "virtualization_storage_systems", label: "Storage Systems"}
  ]
  @entities Enum.map(@tabs, & &1.id)

  @impl true
  def mount(_params, _session, socket) do
    DomainExplorer.mount(socket,
      title: "Virtualization Explorer",
      base_path: @base_path,
      default_entity: @default_entity
    )
  end

  @impl true
  def handle_params(params, uri, socket) do
    DomainExplorer.handle_params(socket, params, uri,
      entities: @entities,
      default_entity: @default_entity
    )
  end

  @impl true
  def handle_event(event, params, socket) do
    DomainExplorer.handle_event(socket, event, params, @base_path)
  end

  @impl true
  def handle_async(name, result, socket) do
    DomainExplorer.handle_async(socket, name, result)
  end

  @impl true
  def render(assigns) do
    summary = build_summary(assigns.active_entity, assigns.results)
    drilldowns = build_drilldowns(assigns.active_entity, assigns.results, assigns.limit)

    assigns =
      assigns
      |> assign(:tabs, @tabs)
      |> assign(:base_path, @base_path)
      |> assign(:summary, summary)
      |> assign(:drilldowns, drilldowns)
      |> assign(:timezone, DomainExplorer.user_timezone(assigns.current_scope))

    ~H"""
    <DomainExplorer.shell
      id="virtualization-live"
      id_prefix="virtualization"
      title="Virtualization Explorer"
      subtitle="Clusters, hypervisor hosts, guests (VMs & containers), datastores, host disks, virtual NICs, and Ceph/storage systems."
      base_path={@base_path}
      tabs={@tabs}
      active_entity={@active_entity}
      entity_meta={@entity_meta}
      results={@results}
      srql={@srql}
      limit={@limit}
      pagination_page={@pagination_page}
      current_scope={@current_scope}
      flash={@flash}
      selected_result={@selected_result}
      series_rows={@series_rows}
      series_loading={@series_loading}
      series_error={@series_error}
      chart_mode={@chart_mode}
      empty_message="No virtualization records matched this query."
    >
      <:summary>
        <div class="space-y-3">
          <DomainExplorer.kpi_strip id="virtualization-kpis" cards={@summary.cards} />

          <DomainExplorer.chart_row
            id="virtualization-charts"
            bar_chart={@summary.bar_chart}
            bar_title={@summary.bar_title}
            gauge_chart={@summary.gauge_chart}
            gauge_title={@summary.gauge_title}
            timezone={@timezone}
          />

          <div
            :if={@drilldowns != []}
            id="virtualization-drilldowns"
            class="flex flex-wrap items-center gap-2 rounded-xl border border-sr-line bg-sr-surface px-4 py-2.5"
          >
            <span class="text-xs font-medium text-sr-muted">Inspect guests on:</span>
            <.ui_button
              :for={item <- @drilldowns}
              id={item.id}
              size="xs"
              variant="ghost"
              patch={item.href}
            >
              {item.label}
            </.ui_button>
          </div>
        </div>
      </:summary>
    </DomainExplorer.shell>
    """
  end

  defp build_summary(entity, rows) do
    healthy =
      DomainExplorer.count_matching(
        rows,
        ["status", "runtime_state", "health", "ceph_health"],
        ["running", "online", "available", "ok", "passed", "health_ok"]
      )

    attention =
      DomainExplorer.count_matching(
        rows,
        ["status", "runtime_state", "health", "ceph_health"],
        ["stopped", "offline", "degraded", "warning", "failed", "unavailable", "health_warn", "health_err"]
      )

    {extra_card, gauge_chart, gauge_title} = entity_utilization(entity, rows)
    {bar_title, bar_keys} = entity_breakdown(entity)
    bar_chart = DomainExplorer.bar_chart(bar_title, DomainExplorer.count_by(rows, bar_keys, 12))

    cards = [
      %{label: "Records", value: Integer.to_string(length(rows))},
      %{label: "Healthy / Running", value: Integer.to_string(healthy), tone: if(healthy > 0, do: :success)},
      %{label: "Stopped / Attention", value: Integer.to_string(attention), tone: if(attention > 0, do: :warning)},
      extra_card
    ]

    %{
      cards: cards,
      bar_title: bar_title,
      bar_chart: bar_chart,
      gauge_title: gauge_title,
      gauge_chart: gauge_chart
    }
  end

  defp entity_utilization("virtualization_datastores", rows) do
    avg_pct = DomainExplorer.average_numeric(rows, "used_percent")
    total_used = DomainExplorer.sum_numeric(rows, "used_bytes")
    total_cap = DomainExplorer.sum_numeric(rows, "total_bytes")

    computed_pct =
      cond do
        is_number(avg_pct) -> avg_pct
        total_cap > 0 -> total_used / total_cap * 100.0
        true -> nil
      end

    card =
      if total_cap > 0 do
        %{
          label: "Storage Used",
          value: DomainExplorer.format_bytes(total_used),
          detail: "of #{DomainExplorer.format_bytes(total_cap)}"
        }
      else
        %{label: "Avg Used", value: DomainExplorer.format_percent(computed_pct)}
      end

    gauge =
      DomainExplorer.gauge_chart("Datastore Used", computed_pct, context: "Across #{length(rows)} datastores")

    {card, gauge, "Storage Utilization"}
  end

  defp entity_utilization("virtualization_guests", rows) do
    used_mem = DomainExplorer.sum_numeric(rows, "memory_used_bytes")
    total_mem = DomainExplorer.sum_numeric(rows, "memory_total_bytes")
    mem_pct = if total_mem > 0, do: used_mem / total_mem * 100.0

    card =
      if total_mem > 0 do
        %{
          label: "Memory Used",
          value: DomainExplorer.format_bytes(used_mem),
          detail: "of #{DomainExplorer.format_bytes(total_mem)}"
        }
      else
        clusters = DomainExplorer.count_distinct(rows, ["host_name", "node", "cluster_name", "cluster"])
        %{label: "Hosts / Clusters", value: Integer.to_string(clusters)}
      end

    gauge =
      DomainExplorer.gauge_chart("Memory Used", mem_pct, context: "Aggregate across returned guests")

    {card, gauge, "Guest Memory Utilization"}
  end

  defp entity_utilization("virtualization_host_disks", rows) do
    total_size = DomainExplorer.sum_numeric(rows, "size_bytes")
    avg_wear = DomainExplorer.average_numeric(rows, "wearout")

    card =
      if total_size > 0 do
        %{label: "Total Capacity", value: DomainExplorer.format_bytes(total_size)}
      else
        hosts = DomainExplorer.count_distinct(rows, ["host_name", "node"])
        %{label: "Hosts", value: Integer.to_string(hosts)}
      end

    gauge =
      DomainExplorer.gauge_chart("Avg Wearout", avg_wear, context: "Reported across returned disks")

    {card, gauge, "Disk Wearout"}
  end

  defp entity_utilization(_entity, rows) do
    clusters = DomainExplorer.count_distinct(rows, ["cluster_name", "cluster", "host_name", "node"])
    {%{label: "Hosts / Clusters", value: Integer.to_string(clusters)}, nil, "Utilization"}
  end

  defp entity_breakdown("virtualization_clusters"), do: {"Clusters by Status", ["status", "provider"]}
  defp entity_breakdown("virtualization_hosts"), do: {"Hosts by Cluster", ["cluster_name", "cluster", "status"]}
  defp entity_breakdown("virtualization_guests"), do: {"Guests by Status", ["status", "runtime_state", "guest_type"]}
  defp entity_breakdown("virtualization_datastores"), do: {"Datastores by Type", ["storage_type", "status"]}
  defp entity_breakdown("virtualization_host_disks"), do: {"Disks by Health", ["health", "status"]}
  defp entity_breakdown("virtualization_network_interfaces"), do: {"Interfaces by Type", ["interface_type", "status"]}

  defp entity_breakdown("virtualization_storage_systems"),
    do: {"Storage by Health", ["ceph_health", "health", "storage_system_type"]}

  defp entity_breakdown(_), do: {"Breakdown", ["status"]}

  defp build_drilldowns("virtualization_hosts", rows, limit) do
    rows
    |> DomainExplorer.distinct_values(["name", "host_name", "node"], 6)
    |> Enum.with_index()
    |> Enum.map(fn {host, idx} ->
      %{
        id: "virtualization-drill-host-#{idx}",
        label: host,
        href: DomainExplorer.filter_href(@base_path, "virtualization_guests", "host_name", host, limit)
      }
    end)
  end

  defp build_drilldowns("virtualization_clusters", rows, limit) do
    rows
    |> DomainExplorer.distinct_values(["name", "cluster_name", "cluster"], 6)
    |> Enum.with_index()
    |> Enum.map(fn {cluster, idx} ->
      %{
        id: "virtualization-drill-cluster-#{idx}",
        label: cluster,
        href: DomainExplorer.filter_href(@base_path, "virtualization_guests", "cluster_name", cluster, limit)
      }
    end)
  end

  defp build_drilldowns(_entity, _rows, _limit), do: []
end
