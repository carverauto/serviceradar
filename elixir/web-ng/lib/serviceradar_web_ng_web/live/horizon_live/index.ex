defmodule ServiceRadarWebNGWeb.HorizonLive.Index do
  @moduledoc """
  Dedicated Horizon Internet Intelligence Explorer (`/observability/horizon`)
  covering all five `horizon_*` SRQL entities (`horizon_outages`, `horizon_bgp`,
  `horizon_zombies`, `horizon_paths`, `horizon_isp_accountability`) with
  severity/provider/ASN/blame-tier summary visualizations derived from returned rows.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.SRQL.DomainExplorer

  @base_path "/observability/horizon"
  @default_entity "horizon_outages"

  @tabs [
    %{id: "horizon_outages", label: "Outages"},
    %{id: "horizon_bgp", label: "BGP Anomalies"},
    %{id: "horizon_zombies", label: "BGP Zombies"},
    %{id: "horizon_paths", label: "Multipath Hops"},
    %{id: "horizon_isp_accountability", label: "ISP Accountability"}
  ]
  @entities Enum.map(@tabs, & &1.id)

  @impl true
  def mount(_params, _session, socket) do
    DomainExplorer.mount(socket,
      title: "Horizon Internet Intelligence",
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
      id="horizon-live"
      id_prefix="horizon"
      title="Horizon Internet Intelligence"
      subtitle="Global outage detections, BGP anomalies, zombie route episodes, multipath hop diagnostics, and hourly ISP accountability."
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
      empty_message="No Horizon intelligence records matched this query."
    >
      <:summary>
        <div class="space-y-3">
          <DomainExplorer.kpi_strip id="horizon-kpis" cards={@summary.cards} />

          <DomainExplorer.chart_row
            id="horizon-charts"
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

  defp build_summary("horizon_outages", rows) do
    active = DomainExplorer.count_matching(rows, ["status"], ["active"])
    critical_major = DomainExplorer.count_matching(rows, ["severity"], ["critical", "major"])
    avg_loss = DomainExplorer.average_numeric(rows, "avg_forwarding_loss_pct")

    cards = [
      %{label: "Outages", value: Integer.to_string(length(rows))},
      %{label: "Active", value: Integer.to_string(active), tone: if(active > 0, do: :error)},
      %{label: "Critical / Major", value: Integer.to_string(critical_major), tone: if(critical_major > 0, do: :warning)},
      %{label: "Avg Forwarding Loss", value: DomainExplorer.format_percent(avg_loss)}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Outages by Severity",
        DomainExplorer.count_by(rows, ["severity", "status", "entity_type"], 10)
      )

    gauge_chart =
      DomainExplorer.gauge_chart("Avg Loss", avg_loss, context: "Across returned outage records")

    %{
      cards: cards,
      bar_title: "Outage Severity Breakdown",
      bar_chart: bar_chart,
      gauge_title: "Forwarding Loss",
      gauge_chart: gauge_chart
    }
  end

  defp build_summary("horizon_bgp", rows) do
    critical = DomainExplorer.count_matching(rows, ["level"], ["critical"])
    unusual = DomainExplorer.count_matching(rows, ["pathsense_band"], ["unusual"])
    prefixes = DomainExplorer.count_distinct(rows, ["prefix"])
    asns = DomainExplorer.count_distinct(rows, ["origin_asn"])

    cards = [
      %{label: "BGP Events", value: Integer.to_string(length(rows))},
      %{label: "Critical", value: Integer.to_string(critical), tone: if(critical > 0, do: :error)},
      %{label: "Unusual PathSense", value: Integer.to_string(unusual), tone: if(unusual > 0, do: :warning)},
      %{label: "Prefixes / ASNs", value: "#{prefixes} / #{asns}"}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Events by Kind",
        DomainExplorer.count_by(rows, ["kind", "pathsense_band", "level"], 10)
      )

    %{
      cards: cards,
      bar_title: "BGP Event Breakdown",
      bar_chart: bar_chart,
      gauge_title: "Severity",
      gauge_chart: nil
    }
  end

  defp build_summary("horizon_zombies", rows) do
    active = DomainExplorer.count_matching(rows, ["status"], ["active"])
    beacons = DomainExplorer.count_truthy(rows, ["is_beacon"])
    prefixes = DomainExplorer.count_distinct(rows, ["prefix"])

    cards = [
      %{label: "Episodes", value: Integer.to_string(length(rows))},
      %{label: "Active", value: Integer.to_string(active), tone: if(active > 0, do: :warning)},
      %{label: "Beacons", value: Integer.to_string(beacons), tone: :info},
      %{label: "Prefixes", value: Integer.to_string(prefixes)}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Episodes by Status",
        DomainExplorer.count_by(rows, ["status", "origin_asn"], 10)
      )

    %{
      cards: cards,
      bar_title: "Zombie Route Breakdown",
      bar_chart: bar_chart,
      gauge_title: "Divergence",
      gauge_chart: nil
    }
  end

  defp build_summary("horizon_paths", rows) do
    targets = DomainExplorer.count_distinct(rows, ["target_id"])
    blackholes = DomainExplorer.count_truthy(rows, ["mtu_blackhole_detected"])
    avg_rtt = DomainExplorer.average_numeric(rows, "avg_rtt_ms")
    avg_loss = DomainExplorer.average_numeric(rows, "forwarding_loss_pct")

    cards = [
      %{label: "Hops", value: Integer.to_string(length(rows))},
      %{label: "Targets", value: Integer.to_string(targets), tone: :info},
      %{label: "MTU Blackholes", value: Integer.to_string(blackholes), tone: if(blackholes > 0, do: :error)},
      %{label: "Avg RTT", value: if(avg_rtt, do: "#{DomainExplorer.format_score(avg_rtt)} ms", else: "—")}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Hops by Provider / ASN",
        DomainExplorer.count_by(rows, ["as_org", "cloud_provider", "asn"], 12)
      )

    gauge_chart =
      DomainExplorer.gauge_chart("Avg Hop Loss", avg_loss, context: "Across returned multipath hops")

    %{
      cards: cards,
      bar_title: "Provider / ASN Distribution",
      bar_chart: bar_chart,
      gauge_title: "Path Loss",
      gauge_chart: gauge_chart
    }
  end

  defp build_summary("horizon_isp_accountability", rows) do
    outages = DomainExplorer.sum_numeric(rows, "active_outage_count")
    anomalies = DomainExplorer.sum_numeric(rows, "bgp_anomaly_count")
    avg_loss = DomainExplorer.average_numeric(rows, "forwarding_loss_pct")

    cards = [
      %{label: "Accountability Rows", value: Integer.to_string(length(rows))},
      %{label: "Active Outages", value: format_int(outages), tone: if(outages > 0, do: :error)},
      %{label: "BGP Anomalies", value: format_int(anomalies), tone: if(anomalies > 0, do: :warning)},
      %{label: "Avg Forwarding Loss", value: DomainExplorer.format_percent(avg_loss)}
    ]

    bar_chart =
      DomainExplorer.bar_chart(
        "Records by Blame Tier",
        DomainExplorer.count_by(rows, ["first_blame_tier", "as_org", "asn"], 12)
      )

    gauge_chart =
      DomainExplorer.gauge_chart("Avg Loss", avg_loss, context: "Across returned accountability rows")

    %{
      cards: cards,
      bar_title: "Blame Tier Breakdown",
      bar_chart: bar_chart,
      gauge_title: "Forwarding Loss",
      gauge_chart: gauge_chart
    }
  end

  defp build_summary(_entity, rows) do
    %{
      cards: [%{label: "Records", value: Integer.to_string(length(rows))}],
      bar_title: "Breakdown",
      bar_chart: nil,
      gauge_title: "Utilization",
      gauge_chart: nil
    }
  end

  defp format_int(num) when is_number(num), do: num |> trunc() |> Integer.to_string()
end
