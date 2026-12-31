defmodule ServiceRadarWebNGWeb.SecurityLive.Index do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Monitoring.OcsfEvent
  alias ServiceRadar.Observability.TrivyFinding
  alias ServiceRadar.VulnerabilityService
  alias ServiceRadarWebNGWeb.SecurityLive.FindingSummary
  alias ServiceRadarWebNGWeb.SRQLQueryPanel
  alias ServiceRadarWebNGWeb.VulnerabilityCheckComponents

  require Ash.Query

  @security_overview_query "in:security_findings log_provider:(trivy,falco,endpoint_inventory,bumblebee) " <>
                             "time:last_7d sort:time:desc limit:25"
  @srql_entities ~w(security_findings scan_activity dns_activity security_events)
  @srql_opts [fallback_path: "/security", default_limit: 50, max_limit: 100]

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Security")
      |> assign(:security_overview, empty_security_overview(:loading))
      |> assign(:vulnerability_service, VulnerabilityCheckComponents.pending())
      |> assign(:selected_trivy_finding_uuid, nil)
      |> assign(:selected_detection_event_id, nil)
      |> assign(:selected_trivy_finding, nil)
      |> assign(:selected_detection, nil)
      |> SRQLQueryPanel.init_srql("security_findings", default_limit: 50)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    {:noreply,
     socket
     |> assign(:selected_trivy_finding_uuid, clean_param(Map.get(params, "finding")))
     |> assign(:selected_detection_event_id, clean_param(Map.get(params, "detection")))
     |> SRQLQueryPanel.sync_query(params, uri, @srql_entities, "security_findings", @srql_opts)
     |> assign_security_overview()
     |> assign_selected_security_details()}
  end

  @impl true
  def handle_event(event, params, socket) do
    if SRQLQueryPanel.srql_event?(event) do
      {:noreply, SRQLQueryPanel.handle_srql_event(socket, event, params, @srql_opts)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path="/security"
      page_title={@page_title}
      srql={@srql}
    >
      <div class="sr-security-page mx-auto w-full max-w-7xl min-w-0 space-y-6 overflow-x-hidden pb-24 font-sans lg:pb-0">
        <SRQLQueryPanel.srql_query_panel
          :if={@srql_query_active}
          id="security-srql-panel"
          srql={@srql}
          rows={@srql_results}
          selected_row={@srql_selected_row}
          clear_path="/security"
          timezone={@current_scope.user.timezone || "Etc/UTC"}
          title="Security Query Results"
        />

        <section class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface text-sr-ink shadow-sr-surface">
          <div class="grid gap-0 lg:grid-cols-[1.05fr_0.95fr]">
            <div class="p-6 sm:p-8">
              <p class="sr-security-eyebrow text-error">Security</p>
              <h1 class="mt-2 text-sr-ink">
                Security analytics workbench
              </h1>
              <p class="mt-3 max-w-2xl text-sm leading-relaxed text-sr-muted">
                Start from the packaged security dashboard for scanner coverage, findings, and DNS activity. Use scoped event links for raw investigation without loading duplicate dashboard frames on this page.
              </p>

              <div class="mt-6 flex flex-wrap gap-2">
                <.ui_button navigate={~p"/dashboards/security-findings"} size="sm" variant="primary">
                  <.icon name="hero-squares-2x2" class="size-4" /> Security Findings
                </.ui_button>
                <.ui_button
                  navigate={
                    observability_href("in:security_findings time:last_7d sort:time:desc limit:100")
                  }
                  size="sm"
                  variant="outline"
                  class="border-sr-line-strong text-sr-ink hover:border-sr-brand hover:bg-sr-brand/10 hover:text-sr-brand"
                >
                  <.icon name="hero-arrow-top-right-on-square" class="size-4" /> Raw Findings
                </.ui_button>
                <.ui_button
                  navigate={~p"/security/visibility"}
                  size="sm"
                  variant="outline"
                  class="border-sr-line-strong text-sr-ink hover:border-sr-brand hover:bg-sr-brand/10 hover:text-sr-brand"
                >
                  <.icon name="hero-eye" class="size-4" /> Passive Visibility
                </.ui_button>
                <.ui_button
                  navigate={~p"/settings/security/vulnerability-service"}
                  size="sm"
                  variant="ghost"
                  class="text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
                >
                  <.icon name="hero-cog-6-tooth" class="size-4" /> Vulnerability Service
                </.ui_button>
              </div>
            </div>

            <div class="border-t border-sr-line bg-sr-subtle/50 p-6 lg:border-l lg:border-t-0">
              <div class="grid gap-3 sm:grid-cols-2">
                <.workflow_card
                  title="Posture dashboard"
                  description="Coverage, severity, class, source, and package panels from the bundled dashboard package."
                  href={~p"/dashboards/security-findings"}
                  icon="hero-chart-bar-square"
                />
                <.workflow_card
                  title="Scanner findings"
                  description="OCSF Finding rows from Trivy, Bumblebee, Falco, endpoint inventory, and add-on sources."
                  href={
                    observability_href(
                      "in:security_findings log_provider:(trivy,falco,endpoint_inventory,bumblebee) " <>
                        "time:last_7d sort:time:desc limit:100"
                    )
                  }
                  icon="hero-shield-exclamation"
                />
                <.workflow_card
                  title="Scan activity"
                  description="OCSF Scan Activity rows that explain scanner runs separately from finding outcomes."
                  href={observability_href("in:scan_activity time:last_7d sort:time:desc limit:80")}
                  icon="hero-magnifying-glass-circle"
                />
                <.workflow_card
                  title="Passive visibility"
                  description="Fleet-wide L7 DPI protocols, classification coverage, JA4/HASSH pivots, and sensor vantage."
                  href={~p"/security/visibility"}
                  icon="hero-eye"
                />
                <.workflow_card
                  title="DNS activity"
                  description="PowerDNS RPZ and policy events normalized as OCSF DNS Activity rows."
                  href={
                    observability_href(
                      "in:dns_activity source:powerdns time:last_24h sort:time:desc limit:80"
                    )
                  }
                  icon="hero-globe-alt"
                />
              </div>
            </div>
          </div>
        </section>

        <div class="grid gap-6 xl:grid-cols-2">
          <.selected_trivy_finding_panel finding={@selected_trivy_finding} />
          <.selected_detection_panel detection={@selected_detection} />
        </div>

        <VulnerabilityCheckComponents.vulnerability_check_notice
          id="security-vulnerability-check"
          service={@vulnerability_service}
          timezone={@current_scope.user.timezone || "Etc/UTC"}
        />

        <.security_overview_panel
          overview={@security_overview}
          timezone={@current_scope.user.timezone || "Etc/UTC"}
        />

        <section class="rounded-sr-surface border border-sr-line bg-sr-surface p-5 text-sr-ink shadow-sr-surface">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <div>
              <h2 class="text-sr-ink">Investigation Shortcuts</h2>
              <p class="text-xs leading-relaxed text-sr-muted">
                Scoped views for common security analytics pivots
              </p>
            </div>
            <.ui_button
              navigate={~p"/dashboards"}
              size="xs"
              variant="ghost"
              class="text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
            >
              Dashboard &amp; Report Library
            </.ui_button>
          </div>

          <div class="mt-4 grid gap-3 md:grid-cols-2 xl:grid-cols-4">
            <.query_shortcut
              label="Critical and high findings"
              query="in:security_findings severity:Critical time:last_7d sort:time:desc limit:100"
            />
            <.query_shortcut
              label="Trivy vulnerabilities"
              query="in:security_findings log_provider:trivy time:last_7d sort:time:desc limit:100"
            />
            <.query_shortcut
              label="Failed scans"
              query="in:scan_activity status:Failure time:last_7d sort:time:desc limit:80"
            />
            <.query_shortcut
              label="DNS blocks"
              query="in:dns_activity source:powerdns time:last_24h sort:time:desc limit:80"
            />
            <.query_shortcut
              label="Unclassified devices"
              query="in:devices unclassified:true limit:100"
            />
            <.query_shortcut
              label="OT / ICS protocols"
              query="in:devices dpi_protocol:(modbus_tcp,bacnet_ip) limit:100"
            />
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  attr(:overview, :map, required: true)
  attr(:timezone, :string, required: true)

  defp security_overview_panel(assigns) do
    ~H"""
    <section class="rounded-sr-surface border border-sr-line bg-sr-surface p-5 text-sr-ink shadow-sr-surface">
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 class="text-sr-ink">Live Posture</h2>
          <p class="text-xs leading-relaxed text-sr-muted">
            Recent security findings from the latest indexed rows
          </p>
        </div>
        <.ui_button
          navigate={observability_href(@overview.query)}
          size="xs"
          variant="ghost"
          class="text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
        >
          Open findings
        </.ui_button>
      </div>

      <div class="mt-4 grid gap-3 md:grid-cols-3">
        <.security_metric label="Recent findings" value={@overview.total} />
        <.security_metric label="Critical / High" value={@overview.critical_high} tone="error" />
        <.security_metric
          label="Active sources"
          value={Enum.count(@overview.source_counts)}
          tone="info"
        />
      </div>

      <div
        :if={@overview.status == :error}
        class="mt-4 rounded-md border border-warning/30 bg-warning/10 p-3 text-sm text-warning"
      >
        Security findings query failed; see logs for the SRQL error.
      </div>

      <div
        :if={@overview.status != :error}
        class="mt-4 grid gap-4 xl:grid-cols-[1fr_1.35fr]"
      >
        <div class="grid gap-3 sm:grid-cols-2 xl:grid-cols-1">
          <.security_count_list title="Severity" rows={@overview.severity_counts} />
          <.security_count_list title="Source" rows={@overview.source_counts} />
        </div>

        <div class="min-w-0 rounded-sr-control border border-sr-line bg-sr-subtle/40">
          <div class="border-b border-sr-line px-4 py-3">
            <h3 class="text-sr-ink">Critical / High Findings</h3>
          </div>
          <div :if={@overview.recent == []} class="px-4 py-6 text-sm text-sr-muted">
            No critical or high findings in the latest indexed rows.
          </div>
          <div :if={@overview.recent != []} class="divide-y divide-sr-line">
            <FindingSummary.finding_card
              :for={finding <- @overview.recent}
              finding={finding}
              timezone={@timezone}
            />
          </div>
        </div>
      </div>
    </section>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  attr(:tone, :string, default: "base")

  defp security_metric(assigns) do
    ~H"""
    <div class="rounded-sr-control border border-sr-line bg-sr-subtle/40 p-4">
      <div class="sr-security-eyebrow text-sr-muted">{@label}</div>
      <div class={["sr-security-metric-value mt-2", metric_tone_class(@tone)]}>
        {@value}
      </div>
    </div>
    """
  end

  attr(:title, :string, required: true)
  attr(:rows, :list, default: [])

  defp security_count_list(assigns) do
    ~H"""
    <div class="rounded-sr-control border border-sr-line bg-sr-subtle/40 p-4">
      <h3 class="text-sr-ink">{@title}</h3>
      <div :if={@rows == []} class="mt-3 text-sm text-sr-muted">No findings</div>
      <div :if={@rows != []} class="mt-3 space-y-2">
        <div :for={row <- @rows} class="flex items-center justify-between gap-3 text-sm">
          <span class="truncate text-sr-muted">{row.label}</span>
          <span class="font-semibold tabular-nums tracking-tight text-sr-ink">{row.count}</span>
        </div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :value, :any, required: true
  attr :timezone, :string, required: true

  def security_finding_time(assigns) do
    ~H"""
    <.user_time
      id={@id}
      value={@value}
      timezone={@timezone}
      style={:compact}
      fallback="—"
    />
    """
  end

  attr(:title, :string, required: true)
  attr(:description, :string, required: true)
  attr(:href, :string, required: true)
  attr(:icon, :string, required: true)

  defp workflow_card(assigns) do
    ~H"""
    <.link
      navigate={@href}
      class="block min-w-0 rounded-sr-control border border-sr-line bg-sr-raised p-4 transition hover:-translate-y-0.5 hover:border-sr-brand/50 hover:bg-sr-subtle focus:outline-none focus-visible:ring-2 focus-visible:ring-sr-focus"
    >
      <div class="flex items-start gap-3">
        <span class="rounded-sr-small border border-sr-line bg-sr-subtle p-2 text-sr-brand">
          <.icon name={@icon} class="size-5" />
        </span>
        <div class="min-w-0">
          <div class="text-sm font-semibold tracking-tight text-sr-ink">{@title}</div>
          <p class="mt-1 text-xs leading-relaxed text-sr-muted">{@description}</p>
        </div>
      </div>
    </.link>
    """
  end

  attr(:label, :string, required: true)
  attr(:query, :string, required: true)

  defp query_shortcut(assigns) do
    ~H"""
    <.link
      navigate={observability_href(@query)}
      class="block rounded-sr-control border border-sr-line bg-sr-subtle/50 p-4 transition hover:border-sr-brand/50 hover:bg-sr-subtle focus:outline-none focus-visible:ring-2 focus-visible:ring-sr-focus"
    >
      <div class="text-sm font-semibold tracking-tight text-sr-ink">{@label}</div>
      <code class="mt-2 block truncate font-mono text-[11px] text-sr-muted">{@query}</code>
    </.link>
    """
  end

  attr(:finding, :any, default: nil)

  defp selected_trivy_finding_panel(assigns) do
    ~H"""
    <section
      :if={@finding}
      id="trivy-finding-detail"
      class="min-w-0 rounded-sr-surface border border-warning/35 bg-sr-surface p-5 text-sr-ink shadow-sr-surface"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0">
          <p class="text-[11px] font-semibold uppercase tracking-wider text-warning">
            Vulnerability Finding
          </p>
          <h2 class="mt-2 text-lg font-semibold tracking-tight text-sr-ink">
            {@finding.finding_id || short_uuid(@finding.finding_uuid)}
          </h2>
          <p class="mt-1 line-clamp-2 text-sm text-sr-muted">
            {@finding.title || @finding.description || "No finding title provided"}
          </p>
        </div>
        <span class={["px-2 py-0.5 text-xs", severity_badge_class(@finding.severity_text)]}>
          {@finding.severity_text || "Unknown"}
        </span>
      </div>

      <div class="mt-5 grid gap-3 sm:grid-cols-2">
        <.security_fact label="Package" value={@finding.package_name || @finding.target} mono />
        <.security_fact label="Package PURL" value={@finding.package_purl} mono />
        <.security_fact label="Installed" value={@finding.installed_version} mono />
        <.security_fact label="Fixed In" value={@finding.fixed_version} mono />
        <.security_fact label="Status" value={@finding.status} />
        <.security_fact label="Image" value={image_reference(@finding)} mono />
        <.security_fact label="Resource" value={@finding.resource_name || @finding.pod_name} mono />
        <.security_fact
          label="Namespace"
          value={
            @finding.resource_namespace || @finding.pod_namespace || @finding.namespace ||
              @finding.cluster_id
          }
          mono
        />
        <.security_fact label="Node" value={@finding.node_name || @finding.host_ip} mono />
        <.security_fact label="Container" value={@finding.container_name} mono />
        <.security_fact label="Owner" value={owner_reference(@finding)} mono />
      </div>

      <div class="mt-5 flex flex-wrap gap-2">
        <.ui_button
          :for={reference <- Enum.take(finding_references(@finding), 3)}
          href={reference}
          size="xs"
          variant="outline"
          class="border-sr-line-strong text-sr-ink hover:border-sr-brand hover:bg-sr-brand/10 hover:text-sr-brand"
          target="_blank"
          rel="noopener noreferrer"
        >
          Reference
        </.ui_button>
        <.ui_button navigate={~p"/events/#{@finding.event_uuid}"} size="xs" variant="ghost">
          Raw report
        </.ui_button>
        <.ui_button patch={~p"/security"} size="xs" variant="ghost">
          Clear selection
        </.ui_button>
      </div>
    </section>
    """
  end

  attr(:detection, :any, default: nil)

  defp selected_detection_panel(assigns) do
    assigns =
      assigns
      |> assign(:evidence, detection_evidence(assigns.detection || %{}))
      |> assign(:detection_id, if(is_map(assigns.detection), do: value(assigns.detection, "id")))

    ~H"""
    <section
      :if={@detection}
      id="runtime-detection-detail"
      class="min-w-0 rounded-sr-surface border border-error/35 bg-sr-surface p-5 text-sr-ink shadow-sr-surface"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0">
          <p class="text-[11px] font-semibold uppercase tracking-wider text-error">
            Runtime Detection Evidence
          </p>
          <h2 class="mt-2 text-lg font-semibold tracking-tight text-sr-ink">
            {@evidence.rule || value(@detection, "short_message") || value(@detection, "message") ||
              "Detection"}
          </h2>
          <p class="mt-1 line-clamp-2 text-sm text-sr-muted">
            {value(@detection, "short_message") || value(@detection, "message") ||
              "No detection message provided"}
          </p>
        </div>
        <span class={["px-2 py-0.5 text-xs", severity_badge(@detection)]}>
          {value(@detection, "severity") || "Unknown"}
        </span>
      </div>

      <div class="mt-5 grid gap-3 sm:grid-cols-2">
        <.security_fact label="Host" value={@evidence.host} mono />
        <.security_fact label="Process" value={@evidence.process} />
        <.security_fact label="Command" value={@evidence.command} mono />
        <.security_fact label="User" value={@evidence.user} />
        <.security_fact label="Container" value={@evidence.container} mono />
        <.security_fact label="Image" value={@evidence.image} mono />
        <.security_fact label="Kubernetes" value={@evidence.kubernetes} mono />
        <.security_fact label="File/Network" value={@evidence.object} mono />
      </div>

      <div class="mt-5 flex flex-wrap gap-2">
        <.ui_button
          :if={@detection_id}
          navigate={~p"/events/#{@detection_id}"}
          size="xs"
          variant="ghost"
        >
          Raw event
        </.ui_button>
        <.ui_button patch={~p"/security"} size="xs" variant="ghost">
          Clear selection
        </.ui_button>
      </div>
    </section>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:mono, :boolean, default: false)

  defp security_fact(assigns) do
    ~H"""
    <div class="min-w-0 rounded-sr-small border border-sr-line bg-sr-subtle/40 p-3">
      <div class="text-[11px] font-semibold uppercase tracking-wider text-sr-muted">
        {@label}
      </div>
      <div class={[
        "mt-1 truncate text-sm tracking-tight text-sr-ink",
        if(@mono, do: "font-mono text-[13px]", else: nil),
        if(blank?(@value), do: "text-sr-muted", else: nil)
      ]}>
        {display_value(@value)}
      </div>
    </div>
    """
  end

  defp assign_security_overview(socket) do
    if connected?(socket) do
      socket
      |> assign(:security_overview, load_security_overview(socket.assigns.current_scope))
      |> assign(:vulnerability_service, VulnerabilityService.status())
    else
      assign(socket, :security_overview, empty_security_overview(:loading))
    end
  end

  defp assign_selected_security_details(socket) do
    if connected?(socket) do
      socket
      |> assign(:selected_trivy_finding, selected_trivy_finding(socket.assigns))
      |> assign(:selected_detection, selected_detection(socket.assigns))
    else
      socket
      |> assign(:selected_trivy_finding, nil)
      |> assign(:selected_detection, nil)
    end
  end

  defp selected_trivy_finding(%{selected_trivy_finding_uuid: nil}), do: nil

  defp selected_trivy_finding(%{selected_trivy_finding_uuid: selected, current_scope: scope}) do
    case Ash.get(TrivyFinding, selected, scope: scope) do
      {:ok, finding} -> finding
      _ -> nil
    end
  end

  defp selected_detection(%{selected_detection_event_id: nil}), do: nil

  defp selected_detection(%{selected_detection_event_id: selected, current_scope: scope}) do
    OcsfEvent
    |> Ash.Query.filter(id == ^selected)
    |> Ash.Query.sort(time: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(scope: scope)
    |> case do
      {:ok, [event | _]} -> event
      {:ok, %{results: [event | _]}} -> event
      _ -> nil
    end
  end

  defp load_security_overview(scope) do
    case srql_module().query(@security_overview_query, %{scope: scope}) do
      {:ok, %{"results" => rows}} when is_list(rows) ->
        FindingSummary.build_overview(rows, @security_overview_query)

      {:ok, %{results: rows}} when is_list(rows) ->
        FindingSummary.build_overview(rows, @security_overview_query)

      _ ->
        empty_security_overview(:error)
    end
  end

  defp empty_security_overview(status) do
    %{
      status: status,
      query: @security_overview_query,
      total: 0,
      critical_high: 0,
      severity_counts: [],
      source_counts: [],
      recent: []
    }
  end

  defp clean_param(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp clean_param(_value), do: nil

  defp finding_references(%{references: references}) when is_list(references) do
    Enum.filter(references, &is_binary/1)
  end

  defp finding_references(_finding), do: []

  defp image_reference(%{image_repository: repository} = finding) when is_binary(repository) and repository != "" do
    case finding.image_tag do
      tag when is_binary(tag) and tag != "" -> "#{repository}:#{tag}"
      _ -> repository
    end
  end

  defp image_reference(%{image_digest: digest}) when is_binary(digest) and digest != "", do: digest

  defp image_reference(_finding), do: nil

  defp owner_reference(%{owner_kind: kind, owner_name: name})
       when is_binary(kind) and kind != "" and is_binary(name) and name != "" do
    "#{kind}/#{name}"
  end

  defp owner_reference(%{owner_name: name}) when is_binary(name) and name != "", do: name
  defp owner_reference(_finding), do: nil

  defp value(%{} = row, key), do: Map.get(row, key) || Map.get(row, known_atom_key(key))
  defp value(_, _key), do: nil

  defp known_atom_key("id"), do: :id
  defp known_atom_key("metadata"), do: :metadata
  defp known_atom_key("raw_data"), do: :raw_data
  defp known_atom_key("severity"), do: :severity
  defp known_atom_key("unmapped"), do: :unmapped
  defp known_atom_key(_), do: nil

  defp detection_evidence(row) when is_map(row) do
    diagnostics = detection_diagnostics(row)
    container = diagnostic_value(diagnostics, ["container"])
    kubernetes = diagnostic_value(diagnostics, ["kubernetes"])
    process = diagnostic_value(diagnostics, ["process"])
    parent = diagnostic_value(diagnostics, ["parent_process"])
    user = diagnostic_value(diagnostics, ["user"])
    host = diagnostic_value(diagnostics, ["host"])
    rule = diagnostic_value(diagnostics, ["rule"])
    file = diagnostic_value(diagnostics, ["file"])
    network = diagnostic_value(diagnostics, ["network"])

    %{
      rule: diagnostic_value(rule, ["name"]) || diagnostic_value(diagnostics, ["rule_name"]),
      host: diagnostic_value(host, ["name"]) || diagnostic_value(diagnostics, ["host_name"]),
      process:
        diagnostic_value(process, ["name"]) ||
          diagnostic_value(parent, ["name"]) ||
          diagnostic_value(diagnostics, ["process_name"]),
      command: diagnostic_value(process, ["command"]) || diagnostic_value(diagnostics, ["command"]),
      user: diagnostic_value(user, ["name"]) || diagnostic_value(diagnostics, ["user_name"]),
      container: container_display(container),
      image: image_display(container),
      kubernetes: kubernetes_display(kubernetes),
      object: detection_object_display(file, network)
    }
  end

  defp detection_evidence(_row), do: %{}

  defp detection_diagnostics(row) when is_map(row) do
    raw = FindingSummary.decode_json_map(value(row, "raw_data"))
    metadata = FindingSummary.decode_json_map(value(row, "metadata"))
    unmapped = FindingSummary.decode_json_map(value(row, "unmapped"))

    first_map([
      Map.get(raw, "diagnostics"),
      get_in(raw, ["security_signal", "diagnostics"]),
      get_in(raw, ["metadata", "security_signal", "diagnostics"]),
      get_in(metadata, ["security_signal", "diagnostics"]),
      Map.get(unmapped, "diagnostics")
    ])
  end

  defp diagnostic_value(value, path) when is_map(value) and is_list(path) do
    Enum.reduce_while(path, value, fn key, acc ->
      cond do
        is_map(acc) and Map.has_key?(acc, key) ->
          {:cont, Map.get(acc, key)}

        is_map(acc) and Map.has_key?(acc, existing_atom_key(key)) ->
          {:cont, Map.get(acc, existing_atom_key(key))}

        true ->
          {:halt, nil}
      end
    end)
  end

  defp diagnostic_value(_value, _path), do: nil

  defp existing_atom_key(key) when is_binary(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp container_display(container) when is_map(container) do
    first_present([
      diagnostic_value(container, ["name"]),
      diagnostic_value(container, ["id"])
    ])
  end

  defp container_display(_container), do: nil

  defp image_display(container) when is_map(container) do
    image = diagnostic_value(container, ["image"])

    cond do
      is_binary(image) ->
        image

      is_map(image) ->
        repository = diagnostic_value(image, ["repository"]) || diagnostic_value(image, ["name"])
        tag = diagnostic_value(image, ["tag"])
        if blank?(tag), do: repository, else: "#{repository}:#{tag}"

      true ->
        nil
    end
  end

  defp image_display(_container), do: nil

  defp kubernetes_display(kubernetes) when is_map(kubernetes) do
    namespace = diagnostic_value(kubernetes, ["namespace"])
    pod = diagnostic_value(kubernetes, ["pod"])

    case {namespace, pod} do
      {nil, nil} -> nil
      {nil, pod} -> pod
      {namespace, nil} -> namespace
      {namespace, pod} -> "#{namespace}/#{pod}"
    end
  end

  defp kubernetes_display(_kubernetes), do: nil

  defp detection_object_display(file, network) do
    first_present([
      diagnostic_value(file || %{}, ["path"]),
      diagnostic_value(network || %{}, ["destination"]),
      diagnostic_value(network || %{}, ["dst"])
    ])
  end

  defp first_present(values), do: Enum.find(values, &(not blank?(&1)))

  defp first_map(values), do: Enum.find(values, &is_map/1) || %{}

  defp severity_badge(row), do: severity_badge_class(value(row, "severity"))
  defp severity_badge_class(value), do: FindingSummary.severity_badge_class(value)

  defp metric_tone_class("error"), do: "text-error"
  defp metric_tone_class("info"), do: "text-info"
  defp metric_tone_class(_tone), do: "text-sr-ink"

  defp blank?(value), do: is_nil(value) or value == ""

  defp display_value(value) when is_binary(value) and value != "", do: value
  defp display_value(value) when is_integer(value), do: Integer.to_string(value)
  defp display_value(value) when is_float(value), do: Float.to_string(value)
  defp display_value(_value), do: "-"

  defp short_uuid(value) when is_binary(value), do: String.slice(value, 0, 8)
  defp short_uuid(value), do: value |> to_string() |> short_uuid()

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp observability_href(query), do: ~p"/observability/events?#{%{q: query}}"
end
