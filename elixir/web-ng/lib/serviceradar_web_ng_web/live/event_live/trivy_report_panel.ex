defmodule ServiceRadarWebNGWeb.EventLive.TrivyReportPanel do
  @moduledoc """
  Extracts and renders structured Trivy findings inside `/events/:id`.

  Secret match text is intentionally never extracted or rendered.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.SecurityLive.FindingSummary

  @atom_keys %{
    "log_provider" => :log_provider,
    "metadata" => :metadata,
    "raw_data" => :raw_data,
    "unmapped" => :unmapped
  }

  def trivy_report?(event) when is_map(event) do
    provider = event |> map_value("log_provider") |> normalize_string()
    raw = FindingSummary.decode_json_map(map_value(event, "raw_data"))
    unmapped = FindingSummary.decode_json_map(map_value(event, "unmapped"))
    inner = inner_report(raw, unmapped)

    provider == "trivy" or present?(report_kind(raw, unmapped, %{})) or
      Enum.any?(~w(checks vulnerabilities secrets), &match?([_ | _], Map.get(inner, &1)))
  end

  def trivy_report?(_event), do: false

  def extract_report(event) when is_map(event) do
    raw = FindingSummary.decode_json_map(map_value(event, "raw_data"))
    unmapped = FindingSummary.decode_json_map(map_value(event, "unmapped"))
    metadata = FindingSummary.decode_json_map(map_value(event, "metadata"))
    inner = inner_report(raw, unmapped)
    checks = extract_checks(Map.get(inner, "checks"))
    vulns = extract_vulnerabilities(Map.get(inner, "vulnerabilities"))
    secrets = extract_secrets(Map.get(inner, "secrets"))

    %{
      report_kind: report_kind(raw, unmapped, metadata),
      target_resource: target_resource(raw, unmapped, metadata),
      namespace: extract_namespace(raw, unmapped, metadata),
      cluster_id: first_text([raw["cluster_id"], unmapped["cluster_id"], sr_meta(metadata, "cluster_id")]),
      scanner: format_scanner(Map.get(inner, "scanner")),
      summary: extract_summary(raw, inner, checks, vulns, secrets),
      checks: checks,
      vulnerabilities: vulns,
      secrets: secrets
    }
  end

  def extract_report(_event) do
    %{
      report_kind: nil,
      target_resource: nil,
      namespace: nil,
      cluster_id: nil,
      scanner: nil,
      summary: [],
      checks: [],
      vulnerabilities: [],
      secrets: []
    }
  end

  attr :id, :string, default: "trivy-report-panel"
  attr :event, :map, required: true

  def panel(assigns) do
    report = extract_report(assigns.event)
    has_findings = report.checks != [] or report.vulnerabilities != [] or report.secrets != []
    assigns = assigns |> assign(:report, report) |> assign(:has_findings, has_findings)

    ~H"""
    <section
      id={@id}
      class="min-w-0 rounded-sr-surface border border-sr-line bg-sr-surface p-5 text-sr-ink shadow-sr-surface"
    >
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="min-w-0">
          <p class="text-[11px] font-semibold uppercase tracking-wider text-sr-muted">
            Trivy Report Details
          </p>
          <h2 class="mt-1 truncate text-base font-semibold tracking-tight text-sr-ink">
            {@report.target_resource || @report.report_kind || "Trivy security report"}
          </h2>
        </div>
        <div :if={@report.summary != []} class="flex flex-wrap items-center gap-1.5">
          <span
            :for={entry <- @report.summary}
            class={[
              "px-2 py-0.5 text-[11px] font-semibold tabular-nums",
              FindingSummary.severity_badge_class(entry.label)
            ]}
          >
            {entry.label}: {entry.count}
          </span>
        </div>
      </div>

      <div class="mt-4 grid gap-2 sm:grid-cols-2 lg:grid-cols-4">
        <.meta_fact label="Report Kind" value={@report.report_kind} />
        <.meta_fact label="Namespace" value={@report.namespace} />
        <.meta_fact label="Cluster" value={@report.cluster_id} />
        <.meta_fact label="Scanner" value={@report.scanner} />
      </div>

      <div
        :if={!@has_findings}
        class="mt-4 rounded-sr-control border border-sr-line bg-sr-subtle/40 px-4 py-3 text-sm text-sr-muted"
      >
        No individual checks, vulnerabilities, or secrets were embedded in this report payload.
      </div>

      <.checks_section :if={@report.checks != []} checks={@report.checks} />
      <.vulns_section :if={@report.vulnerabilities != []} vulnerabilities={@report.vulnerabilities} />
      <.secrets_section :if={@report.secrets != []} secrets={@report.secrets} />
    </section>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, default: nil

  defp meta_fact(assigns) do
    ~H"""
    <div
      :if={present?(@value)}
      class="min-w-0 rounded-sr-small border border-sr-line bg-sr-subtle/40 px-3 py-2"
    >
      <div class="text-[10px] font-semibold uppercase tracking-wider text-sr-muted">{@label}</div>
      <div class="mt-0.5 truncate font-mono text-xs text-sr-ink">{@value}</div>
    </div>
    """
  end

  attr :severity, :string, required: true

  defp sev_badge(assigns) do
    ~H"""
    <span class={["px-1.5 py-0.5 text-[0.65rem]", FindingSummary.severity_badge_class(@severity)]}>
      {@severity}
    </span>
    """
  end

  attr :checks, :list, required: true

  defp checks_section(assigns) do
    ~H"""
    <div class="mt-5 space-y-2">
      <h3 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
        Checks ({length(@checks)})
      </h3>
      <div class="divide-y divide-sr-line overflow-hidden rounded-sr-control border border-sr-line bg-sr-subtle/30">
        <div :for={check <- @checks} class="px-4 py-3">
          <div class="flex min-w-0 flex-wrap items-center gap-2">
            <span class="font-mono text-xs font-semibold text-sr-ink">{check.check_id || "CHECK"}</span>
            <.sev_badge severity={check.severity} />
            <span
              :if={check.success == false}
              class={[
                "rounded-sr-small border border-error/30 bg-error/10",
                "px-1.5 py-0.5 text-[0.65rem] font-semibold text-error"
              ]}
            >
              Failed
            </span>
            <span
              :if={check.success == true}
              class="rounded-sr-small border border-sr-line bg-sr-surface px-1.5 py-0.5 text-[0.65rem] text-sr-muted"
            >
              Passed
            </span>
          </div>
          <div :if={present?(check.title)} class="mt-1 text-sm font-semibold text-sr-ink">
            {check.title}
          </div>
          <p :if={present?(check.description)} class="mt-1 text-xs leading-relaxed text-sr-muted">
            {check.description}
          </p>
          <ul
            :if={check.messages != []}
            class="mt-1.5 list-disc space-y-0.5 pl-4 font-mono text-[11px] text-sr-ink/90"
          >
            <li :for={msg <- check.messages} class="break-words">{msg}</li>
          </ul>
          <div
            :if={present?(check.remediation)}
            class="mt-2 rounded-sr-small border border-sr-line bg-sr-surface px-2.5 py-1.5 text-xs text-sr-muted"
          >
            <span class="font-semibold text-sr-ink">Remediation:</span> {check.remediation}
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr :vulnerabilities, :list, required: true

  defp vulns_section(assigns) do
    ~H"""
    <div class="mt-5 space-y-2">
      <h3 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
        Vulnerabilities ({length(@vulnerabilities)})
      </h3>
      <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-subtle/30">
        <table class="min-w-full divide-y divide-sr-line text-left text-xs">
          <thead class="bg-sr-subtle/60 text-[11px] uppercase tracking-wider text-sr-muted">
            <tr>
              <th class="px-3 py-2 font-semibold">Vulnerability</th>
              <th class="px-3 py-2 font-semibold">Severity</th>
              <th class="px-3 py-2 font-semibold">Package</th>
              <th class="px-3 py-2 font-semibold">Version</th>
              <th class="px-3 py-2 font-semibold">Title</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line">
            <tr :for={v <- @vulnerabilities}>
              <td class="whitespace-nowrap px-3 py-2 font-mono font-semibold text-sr-ink">
                <a
                  :if={present?(v.primary_link)}
                  href={v.primary_link}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="text-sr-brand hover:underline"
                >
                  {v.vuln_id || "CVE"}
                </a>
                <span :if={!present?(v.primary_link)}>{v.vuln_id || "CVE"}</span>
              </td>
              <td class="whitespace-nowrap px-3 py-2"><.sev_badge severity={v.severity} /></td>
              <td class="px-3 py-2 font-mono text-sr-ink">{v.resource || "—"}</td>
              <td class="whitespace-nowrap px-3 py-2 font-mono text-sr-muted">
                {v.installed_version || "—"}<span :if={present?(v.fixed_version)}> → {v.fixed_version}</span>
              </td>
              <td class="min-w-[14rem] px-3 py-2 text-sr-muted">{v.title || "—"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :secrets, :list, required: true

  defp secrets_section(assigns) do
    ~H"""
    <div class="mt-5 space-y-2">
      <h3 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
        Secrets ({length(@secrets)})
      </h3>
      <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-subtle/30">
        <table class="min-w-full divide-y divide-sr-line text-left text-xs">
          <thead class="bg-sr-subtle/60 text-[11px] uppercase tracking-wider text-sr-muted">
            <tr>
              <th class="px-3 py-2 font-semibold">Rule</th>
              <th class="px-3 py-2 font-semibold">Severity</th>
              <th class="px-3 py-2 font-semibold">Category</th>
              <th class="px-3 py-2 font-semibold">Title</th>
              <th class="px-3 py-2 font-semibold">Target</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line">
            <tr :for={s <- @secrets}>
              <td class="whitespace-nowrap px-3 py-2 font-mono font-semibold text-sr-ink">
                {s.rule_id || "RULE"}
              </td>
              <td class="whitespace-nowrap px-3 py-2"><.sev_badge severity={s.severity} /></td>
              <td class="px-3 py-2 font-mono text-sr-muted">{s.category || "—"}</td>
              <td class="px-3 py-2 text-sr-ink">{s.title || "—"}</td>
              <td class="px-3 py-2 font-mono text-sr-muted">{s.target || "—"}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  defp inner_report(raw, unmapped) do
    outer = FindingSummary.decode_json_map(Map.get(raw, "report") || Map.get(unmapped, "report"))
    if is_map(Map.get(outer, "report")), do: Map.get(outer, "report"), else: outer
  end

  defp report_kind(raw, unmapped, metadata) do
    outer = FindingSummary.decode_json_map(Map.get(raw, "report"))
    first_text([raw["report_kind"], outer["kind"], unmapped["report_kind"], sr_meta(metadata, "report_kind")])
  end

  defp target_resource(raw, unmapped, metadata) do
    owner = FindingSummary.decode_json_map(raw["owner_ref"] || unmapped["owner_ref"])
    kind = text_value(owner["kind"])
    name = text_value(owner["name"])
    label = if(present?(kind) and present?(name), do: "#{kind}/#{name}", else: name)
    first_text([label, sr_meta(metadata, "resource_name"), sr_meta(metadata, "owner_ref")])
  end

  defp extract_namespace(raw, unmapped, metadata) do
    owner = FindingSummary.decode_json_map(raw["owner_ref"] || unmapped["owner_ref"])
    outer_meta = raw |> Map.get("report") |> FindingSummary.decode_json_map() |> Map.get("metadata")
    outer_meta = FindingSummary.decode_json_map(outer_meta)
    first_text([owner["namespace"], raw["namespace"], outer_meta["namespace"], sr_meta(metadata, "namespace")])
  end

  defp format_scanner(%{} = scanner) do
    case {text_value(scanner["name"]), text_value(scanner["version"])} do
      {n, v} when is_binary(n) and is_binary(v) -> "#{n} #{v}"
      {n, _} when is_binary(n) -> n
      _ -> nil
    end
  end

  defp format_scanner(_), do: nil

  defp extract_summary(raw, inner, checks, vulns, secrets) do
    summary = FindingSummary.decode_json_map(raw["summary"] || inner["summary"])

    counts =
      [{"Critical", "criticalCount"}, {"High", "highCount"}, {"Medium", "mediumCount"}, {"Low", "lowCount"}]
      |> Enum.map(fn {label, key} -> %{label: label, count: summary[key]} end)
      |> Enum.filter(&(is_integer(&1.count) and &1.count > 0))

    if counts == [] do
      (Enum.filter(checks, &(&1.success != true)) ++ vulns ++ secrets)
      |> Enum.map(& &1.severity)
      |> Enum.frequencies()
      |> Enum.map(fn {label, count} -> %{label: label, count: count} end)
      |> Enum.sort_by(&FindingSummary.severity_rank(&1.label))
    else
      counts
    end
  end

  defp extract_checks(items) when is_list(items) do
    items
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn item ->
      %{
        check_id: text_value(item["checkID"] || item["check_id"]),
        severity: FindingSummary.severity_label(item["severity"]),
        success: item["success"],
        title: text_value(item["title"]),
        description: text_value(item["description"]),
        remediation: text_value(item["remediation"]),
        messages: item |> Map.get("messages") |> clean_string_list()
      }
    end)
    |> Enum.sort_by(fn check ->
      {if(check.success == true, do: 1, else: 0), FindingSummary.severity_rank(check.severity), check.check_id || ""}
    end)
  end

  defp extract_checks(_), do: []

  defp extract_vulnerabilities(items) when is_list(items) do
    items
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn item ->
      %{
        vuln_id: text_value(item["vulnerabilityID"] || item["vulnerability_id"]),
        severity: FindingSummary.severity_label(item["severity"]),
        resource: text_value(item["resource"]),
        installed_version: text_value(item["installedVersion"] || item["installed_version"]),
        fixed_version: text_value(item["fixedVersion"] || item["fixed_version"]),
        title: text_value(item["title"]),
        primary_link: safe_http_url(item["primaryLink"] || item["primary_link"])
      }
    end)
    |> Enum.sort_by(&{FindingSummary.severity_rank(&1.severity), &1.vuln_id || ""})
  end

  defp extract_vulnerabilities(_), do: []

  defp extract_secrets(items) when is_list(items) do
    items
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn item ->
      %{
        rule_id: text_value(item["ruleID"] || item["rule_id"]),
        severity: FindingSummary.severity_label(item["severity"]),
        category: text_value(item["category"]),
        title: text_value(item["title"]),
        target: text_value(item["target"])
      }
    end)
    |> Enum.sort_by(&{FindingSummary.severity_rank(&1.severity), &1.rule_id || ""})
  end

  defp extract_secrets(_), do: []

  defp sr_meta(metadata, key) do
    metadata |> Map.get("service_radar") |> FindingSummary.decode_json_map() |> Map.get(key)
  end

  defp map_value(%{} = map, key), do: Map.get(map, key) || Map.get(map, Map.get(@atom_keys, key))

  defp clean_string_list(list) when is_list(list), do: list |> Enum.map(&text_value/1) |> Enum.filter(&present?/1)
  defp clean_string_list(_), do: []

  defp safe_http_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    case URI.parse(trimmed) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> trimmed
      _ -> nil
    end
  end

  defp safe_http_url(_), do: nil

  defp first_text(values), do: values |> Enum.map(&text_value/1) |> Enum.find(&present?/1)

  defp text_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text_value(_), do: nil
  defp normalize_string(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize_string(_), do: ""
  defp present?(value), do: is_binary(value) and value != ""
end
