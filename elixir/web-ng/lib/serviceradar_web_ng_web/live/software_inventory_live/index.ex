defmodule ServiceRadarWebNGWeb.SoftwareInventoryLive.Index do
  @moduledoc """
  Dedicated Endpoint Software & Vulnerability Explorer (`/inventory/software`)
  covering `endpoint_packages`, `endpoint_package_catalog`,
  `endpoint_inventory_status`, and `endpoint_vulnerability_assessments` with
  severity/KEV/CVSS/ecosystem visualizations derived from returned rows.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.SRQL.DomainExplorer

  @base_path "/inventory/software"
  @default_entity "endpoint_packages"

  @tabs [
    %{id: "endpoint_packages", label: "Packages"},
    %{id: "endpoint_package_catalog", label: "Package Catalog"},
    %{id: "endpoint_inventory_status", label: "Scan Status"},
    %{id: "endpoint_vulnerability_assessments", label: "Vulnerabilities"}
  ]
  @entities Enum.map(@tabs, & &1.id)

  @impl true
  def mount(_params, _session, socket) do
    DomainExplorer.mount(socket,
      title: "Software & Vulnerability Explorer",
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

    assigns =
      assigns
      |> assign(:tabs, @tabs)
      |> assign(:base_path, @base_path)
      |> assign(:summary, summary)
      |> assign(:timezone, DomainExplorer.user_timezone(assigns.current_scope))

    ~H"""
    <DomainExplorer.shell
      id="software-inventory-live"
      id_prefix="software"
      title="Software & Vulnerability Explorer"
      subtitle="Installed endpoint packages, normalized package catalog, inventory scan freshness, and CVE/KEV vulnerability assessments."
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
      empty_message="No software or vulnerability records matched this query."
    >
      <:summary>
        <div class="space-y-3">
          <DomainExplorer.kpi_strip id="software-kpis" cards={@summary.cards} />

          <DomainExplorer.chart_row
            id="software-charts"
            bar_chart={@summary.bar_chart}
            bar_title={@summary.bar_title}
            gauge_chart={@summary.gauge_chart}
            gauge_title={@summary.gauge_title}
            timezone={@timezone}
          />
        </div>
      </:summary>
    </DomainExplorer.shell>
    """
  end

  defp build_summary("endpoint_vulnerability_assessments", rows) do
    kev_count = DomainExplorer.count_truthy(rows, ["kev"])
    critical_high = DomainExplorer.count_matching(rows, ["severity"], ["critical", "high"])
    avg_cvss = DomainExplorer.average_numeric(rows, "cvss_score")
    devices = DomainExplorer.count_distinct(rows, ["device_uid", "device_id"])

    cards = [
      %{label: "Assessments", value: Integer.to_string(length(rows))},
      %{label: "KEV Listed", value: Integer.to_string(kev_count), tone: if(kev_count > 0, do: :error)},
      %{label: "Critical / High", value: Integer.to_string(critical_high), tone: if(critical_high > 0, do: :warning)},
      %{
        label: "Avg CVSS",
        value: DomainExplorer.format_score(avg_cvss),
        detail: "#{devices} #{if devices == 1, do: "device", else: "devices"}"
      }
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Assessments by Severity",
        DomainExplorer.count_by(rows, ["severity", "status"], 10)
      )

    gauge_chart =
      DomainExplorer.gauge_chart("Avg CVSS Score", avg_cvss,
        max: 10.0,
        unit: "",
        context: "Scale 0–10 across returned assessments"
      )

    %{
      cards: cards,
      bar_title: "Severity Distribution",
      bar_chart: bar_chart,
      gauge_title: "CVSS Exposure",
      gauge_chart: gauge_chart
    }
  end

  defp build_summary("endpoint_inventory_status", rows) do
    current_count = DomainExplorer.count_truthy(rows, ["current"])

    fresh_count =
      DomainExplorer.count_matching(rows, ["freshness", "freshness_verdict", "state"], [
        "fresh",
        "current",
        "ok",
        "complete"
      ])

    stale_count =
      DomainExplorer.count_matching(rows, ["freshness", "freshness_verdict", "state"], [
        "stale",
        "expired",
        "failed",
        "error",
        "partial"
      ])

    devices = DomainExplorer.count_distinct(rows, ["device_uid", "device_id"])

    cards = [
      %{label: "Scan Records", value: Integer.to_string(length(rows))},
      %{label: "Current Scans", value: Integer.to_string(current_count), tone: if(current_count > 0, do: :success)},
      %{label: "Stale / Attention", value: Integer.to_string(stale_count), tone: if(stale_count > 0, do: :warning)},
      %{label: "Devices", value: Integer.to_string(devices), detail: "#{fresh_count} fresh"}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Scans by Freshness",
        DomainExplorer.count_by(rows, ["freshness", "freshness_verdict", "coverage_state", "state"], 10)
      )

    %{
      cards: cards,
      bar_title: "Scan Freshness Breakdown",
      bar_chart: bar_chart,
      gauge_title: "Coverage",
      gauge_chart: nil
    }
  end

  defp build_summary(_package_entity, rows) do
    ecosystems = DomainExplorer.count_distinct(rows, ["ecosystem", "package_manager", "manager"])
    kev_flagged = DomainExplorer.count_truthy(rows, ["kev"])
    devices = DomainExplorer.count_distinct(rows, ["device_uid", "device_id"])

    cards = [
      %{label: "Packages", value: Integer.to_string(length(rows))},
      %{label: "Ecosystems", value: Integer.to_string(ecosystems), tone: :info},
      %{label: "KEV Flagged", value: Integer.to_string(kev_flagged), tone: if(kev_flagged > 0, do: :error)},
      %{label: "Devices", value: Integer.to_string(devices)}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Packages by Ecosystem",
        DomainExplorer.count_by(rows, ["ecosystem", "package_manager", "manager"], 12)
      )

    %{
      cards: cards,
      bar_title: "Ecosystem Breakdown",
      bar_chart: bar_chart,
      gauge_title: "Coverage",
      gauge_chart: nil
    }
  end
end
