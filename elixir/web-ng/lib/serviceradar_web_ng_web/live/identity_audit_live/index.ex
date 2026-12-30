defmodule ServiceRadarWebNGWeb.IdentityAuditLive.Index do
  @moduledoc """
  Dedicated Identity & Audit Explorer (`/devices/identity`) covering all eight
  identity reconciliation and audit SRQL entities (`merge_audit`,
  `device_revival_audit`, `device_identifiers`, `device_availability_history`,
  `source_fact_disagreements`, `identity_reconciliation_runs`,
  `identity_evidence_edges`, `identity_decisions`) with KPI and breakdown chart
  summaries derived from returned rows.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.SRQL.DomainExplorer

  @base_path "/devices/identity"
  @default_entity "merge_audit"

  @tabs [
    %{id: "merge_audit", label: "Merges"},
    %{id: "device_revival_audit", label: "Revivals"},
    %{id: "device_identifiers", label: "Identifiers"},
    %{id: "device_availability_history", label: "Availability History"},
    %{id: "source_fact_disagreements", label: "Fact Disagreements"},
    %{id: "identity_reconciliation_runs", label: "Reconciliation Runs"},
    %{id: "identity_evidence_edges", label: "Evidence Edges"},
    %{id: "identity_decisions", label: "Decisions"}
  ]
  @entities Enum.map(@tabs, & &1.id)

  @impl true
  def mount(_params, _session, socket) do
    DomainExplorer.mount(socket,
      title: "Identity & Audit Explorer",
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
      id="identity-audit-live"
      id_prefix="identity"
      title="Identity & Audit Explorer"
      subtitle="Device merge chains, revival audit log, identifiers, availability transitions, source-fact disagreements, reconciliation runs, evidence edges, and decisions."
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
      empty_message="No identity or audit records matched this query."
    >
      <:summary>
        <div class="space-y-3">
          <DomainExplorer.kpi_strip id="identity-kpis" cards={@summary.cards} />

          <DomainExplorer.chart_row
            id="identity-charts"
            bar_chart={@summary.bar_chart}
            bar_title={@summary.bar_title}
            timezone={@timezone}
          />
        </div>
      </:summary>
    </DomainExplorer.shell>
    """
  end

  defp build_summary(entity, rows) do
    unique_devices =
      DomainExplorer.count_distinct(rows, [
        "device_id",
        "device_uid",
        "from_device_id",
        "to_device_id",
        "device"
      ])

    {third_card, fourth_card, bar_title, bar_keys} = entity_details(entity, rows)

    cards = [
      %{label: "Records", value: Integer.to_string(length(rows))},
      %{label: "Unique Devices", value: Integer.to_string(unique_devices), tone: :info},
      third_card,
      fourth_card
    ]

    bar_chart = DomainExplorer.bar_chart(bar_title, DomainExplorer.count_by(rows, bar_keys, 12))

    %{
      cards: cards,
      bar_title: bar_title,
      bar_chart: bar_chart
    }
  end

  defp entity_details("merge_audit", rows) do
    sources = DomainExplorer.count_distinct(rows, ["source"])
    reasons = DomainExplorer.count_distinct(rows, ["reason"])

    {
      %{label: "Sources", value: Integer.to_string(sources)},
      %{label: "Reasons", value: Integer.to_string(reasons)},
      "Merges by Reason",
      ["reason", "source"]
    }
  end

  defp entity_details("device_revival_audit", rows) do
    apps = DomainExplorer.count_distinct(rows, ["revived_by_application"])
    reasons = DomainExplorer.count_distinct(rows, ["previous_deleted_reason"])

    {
      %{label: "Reviving Apps", value: Integer.to_string(apps), tone: if(apps > 0, do: :warning)},
      %{label: "Prior Reasons", value: Integer.to_string(reasons)},
      "Revivals by Prior Reason",
      ["previous_deleted_reason", "revived_by_application"]
    }
  end

  defp entity_details("device_identifiers", rows) do
    verified = DomainExplorer.count_truthy(rows, ["verified"])
    types = DomainExplorer.count_distinct(rows, ["identifier_type"])

    {
      %{label: "Verified", value: Integer.to_string(verified), tone: if(verified > 0, do: :success)},
      %{label: "Identifier Types", value: Integer.to_string(types)},
      "Identifiers by Type",
      ["identifier_type", "confidence"]
    }
  end

  defp entity_details("device_availability_history", rows) do
    conflicts = DomainExplorer.count_truthy(rows, ["conflict"])
    down = DomainExplorer.count_matching(rows, ["to_state"], ["unavailable"])

    {
      %{label: "Transitions to Down", value: Integer.to_string(down), tone: if(down > 0, do: :warning)},
      %{label: "Conflicts", value: Integer.to_string(conflicts), tone: if(conflicts > 0, do: :error)},
      "Transitions by Target State",
      ["to_state", "authority_class"]
    }
  end

  defp entity_details("source_fact_disagreements", rows) do
    open = DomainExplorer.count_matching(rows, ["status"], ["open"])
    cfg_conflicts = DomainExplorer.count_truthy(rows, ["configuration_conflict"])

    {
      %{label: "Open", value: Integer.to_string(open), tone: if(open > 0, do: :warning)},
      %{label: "Config Conflicts", value: Integer.to_string(cfg_conflicts), tone: if(cfg_conflicts > 0, do: :error)},
      "Disagreements by Fact Key",
      ["fact_key", "status"]
    }
  end

  defp entity_details("identity_reconciliation_runs", rows) do
    completed = DomainExplorer.count_matching(rows, ["status"], ["completed"])
    failed = DomainExplorer.count_matching(rows, ["status"], ["failed"])

    {
      %{label: "Completed", value: Integer.to_string(completed), tone: if(completed > 0, do: :success)},
      %{label: "Failed", value: Integer.to_string(failed), tone: if(failed > 0, do: :error)},
      "Runs by Status",
      ["status", "trigger"]
    }
  end

  defp entity_details("identity_evidence_edges", rows) do
    types = DomainExplorer.count_distinct(rows, ["identifier_type"])
    depths = DomainExplorer.count_distinct(rows, ["depth"])

    {
      %{label: "Identifier Types", value: Integer.to_string(types)},
      %{label: "Depths", value: Integer.to_string(depths)},
      "Evidence by Identifier Type",
      ["identifier_type", "depth"]
    }
  end

  defp entity_details("identity_decisions", rows) do
    kinds = DomainExplorer.count_distinct(rows, ["decision_kind"])
    sources = DomainExplorer.count_distinct(rows, ["source"])

    {
      %{label: "Decision Kinds", value: Integer.to_string(kinds)},
      %{label: "Sources", value: Integer.to_string(sources)},
      "Decisions by Kind",
      ["decision_kind", "reason"]
    }
  end

  defp entity_details(_entity, _rows) do
    {
      %{label: "Details", value: "—"},
      %{label: "Sources", value: "—"},
      "Breakdown",
      ["status"]
    }
  end
end
