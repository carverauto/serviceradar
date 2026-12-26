defmodule ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows do
  @moduledoc """
  Builds and upserts the CNPG `platform.trivy_reports` / `platform.trivy_findings`
  rows for one `TrivyReportInput`, using the same columns, conflict targets and
  finding fingerprint as `ServiceRadar.EventWriter.Processors.TrivyReports`.

  `report_json` is the raw Trivy sidecar payload; `report_key` is the report
  UUID the Rust writer derived for it. `last_promoted_digest` is never written
  here: it advances only after the transition is published and alerted.
  """

  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.OCSF

  @finding_severity_map %{
    "critical" => 5,
    "high" => 4,
    "medium" => 3,
    "low" => 2,
    "none" => 1,
    "info" => 1,
    "informational" => 1
  }

  @report_update_columns [
    :observed_at,
    :log_uuid,
    :report_kind,
    :cluster_id,
    :namespace,
    :name,
    :uid,
    :resource_version,
    :resource_kind,
    :resource_name,
    :resource_namespace,
    :pod_name,
    :pod_namespace,
    :pod_uid,
    :pod_ip,
    :host_ip,
    :node_name,
    :container_name,
    :owner_kind,
    :owner_name,
    :owner_uid,
    :severity_id,
    :severity_text,
    :status_id,
    :findings_count,
    :summary,
    :owner_ref,
    :correlation,
    :report_metadata,
    :report_payload,
    :raw_payload,
    :updated_at
  ]

  @finding_columns [
    :event_uuid,
    :log_uuid,
    :observed_at,
    :report_kind,
    :cluster_id,
    :namespace,
    :agent_id,
    :device_uid,
    :resource_kind,
    :resource_name,
    :resource_namespace,
    :pod_name,
    :pod_namespace,
    :pod_uid,
    :pod_ip,
    :host_ip,
    :node_name,
    :container_name,
    :owner_kind,
    :owner_name,
    :owner_uid,
    :image_repository,
    :image_tag,
    :image_digest,
    :finding_type,
    :finding_id,
    :target,
    :title,
    :severity_text,
    :severity_id,
    :status,
    :package_name,
    :package_purl,
    :installed_version,
    :fixed_version,
    :description,
    :references,
    :raw_finding,
    :updated_at
  ]

  @doc """
  Upserts the report row and its findings inside `repo.transaction/1`, returning
  the `last_promoted_digest` recorded before this delivery (read under
  `FOR UPDATE`).
  """
  @spec upsert(map(), module()) ::
          {:ok, %{previous_promoted_digest: String.t() | nil}} | {:error, term()}
  def upsert(input, repo \\ ServiceRadar.Repo) do
    with {:ok, report_uuid} <- cast_uuid(get(input, :report_key)),
         {:ok, payload} <- decode_report(get(input, :report_json)) do
      observed_at = observed_at(get(input, :observed_at_ns))
      report = report_row(input, payload, report_uuid, observed_at)
      findings = finding_rows(input, payload, report_uuid, observed_at)

      repo.transaction(fn ->
        previous = previous_digest(repo, report_uuid)

        BulkInsert.insert_all(repo, "trivy_reports", [report],
          on_conflict: {:replace, @report_update_columns},
          conflict_target: [:event_uuid],
          returning: false
        )

        BulkInsert.insert_all(repo, "trivy_findings", Enum.uniq_by(findings, & &1.fingerprint),
          on_conflict: {:replace, @finding_columns},
          conflict_target: [:fingerprint],
          returning: false
        )

        %{previous_promoted_digest: previous}
      end)
    end
  end

  defp previous_digest(repo, report_uuid) do
    case repo.query!(
           "SELECT last_promoted_digest FROM platform.trivy_reports WHERE event_uuid = $1 FOR UPDATE",
           [Ecto.UUID.dump!(report_uuid)]
         ) do
      %{rows: [[digest]]} -> digest
      %{rows: []} -> nil
    end
  end

  defp report_row(input, payload, report_uuid, observed_at) do
    context = context(payload)
    report = map(payload["report"])
    report_payload = map(report["report"])
    summary = map(payload["summary"])
    severity_id = int(get(input, :severity_id))
    findings_count = int(get(input, :finding_count))
    now = DateTime.utc_now()

    Map.merge(context_columns(context), %{
      event_uuid: Ecto.UUID.dump!(report_uuid),
      observed_at: observed_at,
      log_uuid: Ecto.UUID.dump!(log_uuid(get(input, :observation_id), observed_at)),
      report_kind: str(get(input, :report_kind)) || str(payload["report_kind"]) || "TrivyReport",
      cluster_id: str(get(input, :cluster_id)) || str(payload["cluster_id"]),
      namespace: str(get(input, :namespace)) || str(payload["namespace"]),
      name: str(payload["name"]),
      uid: str(payload["uid"]),
      resource_version: str(payload["resource_version"]),
      severity_id: severity_id,
      severity_text: severity_id |> OCSF.severity_name() |> String.upcase(),
      status_id: status_id(severity_id, findings_count),
      findings_count: findings_count,
      summary: if(map_size(summary) > 0, do: summary, else: map(report_payload["summary"])),
      owner_ref: map(payload["owner_ref"]),
      correlation: map(payload["correlation"]),
      report_metadata: map(report["metadata"]),
      report_payload: report_payload,
      raw_payload: payload,
      created_at: now,
      updated_at: now
    })
  end

  defp finding_rows(input, payload, report_uuid, observed_at) do
    context = context(payload)
    report_payload = map(get_in(payload, ["report", "report"]))
    artifact = map(report_payload["artifact"])
    now = DateTime.utc_now()

    common =
      context
      |> context_columns()
      |> Map.merge(%{
        event_uuid: Ecto.UUID.dump!(report_uuid),
        log_uuid: Ecto.UUID.dump!(log_uuid(get(input, :observation_id), observed_at)),
        observed_at: observed_at,
        report_kind:
          str(get(input, :report_kind)) || str(payload["report_kind"]) || "TrivyReport",
        cluster_id: str(get(input, :cluster_id)) || str(payload["cluster_id"]),
        namespace: str(get(input, :namespace)) || str(payload["namespace"]),
        agent_id: agent_id(context),
        device_uid: device_uid(input, payload, context),
        image_repository: str(artifact["repository"]),
        image_tag: str(artifact["tag"]),
        image_digest: str(artifact["digest"]),
        target: target(artifact, context),
        created_at: now,
        updated_at: now
      })

    vulnerabilities =
      for v <- list(report_payload["vulnerabilities"]), is_map(v) do
        finding(common, "vulnerability", v, %{
          finding_id: pick(v, ["vulnerabilityID", "VulnerabilityID", "id"]),
          title_keys: ["title", "Title"],
          status: pick(v, ["status", "Status"]) || "open",
          package_name: pick(v, ["pkgName", "PkgName", "packageName"]),
          package_purl: package_purl(v),
          installed_version: pick(v, ["installedVersion", "InstalledVersion"]),
          fixed_version: pick(v, ["fixedVersion", "FixedVersion"]),
          description: pick(v, ["description", "Description"])
        })
      end

    checks =
      for c <- list(report_payload["checks"]), is_map(c), c["success"] in [false, "false", 0] do
        row =
          finding(common, "config_check", c, %{
            finding_id: pick(c, ["checkID", "CheckID", "id"]),
            title_keys: ["title", "checkTitle", "name"],
            status: "fail",
            description: pick(c, ["description", "messages", "message"])
          })

        if is_nil(row.title), do: fingerprinted(%{row | title: "failed_check"}), else: row
      end

    secrets =
      for s <- list(report_payload["secrets"]), is_map(s) do
        finding(common, "secret", s, %{
          finding_id: pick(s, ["ruleID", "RuleID", "id"]),
          title_keys: ["title", "category", "rule"],
          status: "open",
          description: pick(s, ["description", "match", "message"])
        })
      end

    vulnerabilities ++ checks ++ secrets
  end

  defp finding(common, type, raw, attrs) do
    severity_text = String.upcase(str(raw["severity"]) || "UNKNOWN")

    common
    |> Map.merge(%{
      finding_type: type,
      finding_id: attrs.finding_id,
      title: pick(raw, attrs.title_keys) || attrs.finding_id,
      severity_text: severity_text,
      severity_id: Map.get(@finding_severity_map, String.downcase(severity_text), 0),
      status: attrs.status,
      package_name: Map.get(attrs, :package_name),
      package_purl: Map.get(attrs, :package_purl),
      installed_version: Map.get(attrs, :installed_version),
      fixed_version: Map.get(attrs, :fixed_version),
      description: attrs.description,
      references: pick_list(raw, ["references", "links"]),
      raw_finding: raw
    })
    |> fingerprinted()
  end

  defp fingerprinted(row) do
    source =
      Enum.map_join(
        [
          row.event_uuid,
          row.finding_type,
          row.finding_id,
          row.title,
          row.package_name,
          row.target,
          row.pod_ip
        ],
        "|",
        &to_text/1
      )

    Map.put(row, :fingerprint, Base.encode16(:crypto.hash(:sha256, source), case: :lower))
  end

  defp context(payload) do
    correlation = map(payload["correlation"])
    labels = map(get_in(payload, ["report", "metadata", "labels"]))
    owner = map(payload["owner_ref"])
    resource_kind = first([correlation["resource_kind"], labels["trivy-operator.resource.kind"]])

    resource_name =
      first([
        correlation["resource_name"],
        labels["trivy-operator.resource.name"],
        payload["name"]
      ])

    resource_namespace =
      first([
        correlation["resource_namespace"],
        labels["trivy-operator.resource.namespace"],
        payload["namespace"]
      ])

    owner_kind = first([correlation["owner_kind"], owner["kind"]])
    owner_name = first([correlation["owner_name"], owner["name"]])
    owner_uid = first([correlation["owner_uid"], owner["uid"]])

    pod_name =
      first([
        correlation["pod_name"],
        cond do
          pod?(resource_kind) -> resource_name
          pod?(owner_kind) -> owner_name
          true -> nil
        end
      ])

    %{
      "agent_id" => first([correlation["agent_id"], payload["agent_id"]]),
      "device_uid" => first([correlation["device_uid"], payload["device_uid"]]),
      "partition" => first([correlation["partition"], payload["partition"]]),
      "resource_kind" => resource_kind,
      "resource_name" => resource_name,
      "resource_namespace" => resource_namespace,
      "container_name" => first([correlation["container_name"]]),
      "owner_kind" => owner_kind,
      "owner_name" => owner_name,
      "owner_uid" => owner_uid,
      "pod_name" => pod_name,
      "pod_namespace" =>
        first([correlation["pod_namespace"], if(pod_name, do: resource_namespace)]),
      "pod_uid" => first([correlation["pod_uid"], if(pod?(owner_kind), do: owner_uid)]),
      "pod_ip" => first([correlation["pod_ip"]]),
      "host_ip" => first([correlation["host_ip"]]),
      "node_name" => first([correlation["node_name"]])
    }
  end

  defp context_columns(context) do
    for key <- ~w(resource_kind resource_name resource_namespace pod_name pod_namespace pod_uid
                  pod_ip host_ip node_name container_name owner_kind owner_name owner_uid),
        into: %{},
        do: {String.to_existing_atom(key), context[key]}
  end

  defp agent_id(context) do
    case {str(context["agent_id"]), context["node_name"]} do
      {agent, _} when is_binary(agent) -> agent
      {nil, nil} -> nil
      {nil, "agent-" <> _ = node} -> node
      {nil, node} -> "agent-#{node}"
    end
  end

  defp device_uid(input, payload, context) do
    correlation = map(payload["correlation"])

    explicit =
      str(get(input, :device_uid)) || str(context["device_uid"]) ||
        str(correlation["device_id"]) || str(payload["device_id"])

    DeviceCorrelation.resolve(%{
      device_uid: explicit,
      agent_id: agent_id(context),
      pod_uid: context["pod_uid"],
      pod_namespace: context["pod_namespace"],
      pod_name: context["pod_name"],
      container_id: context["container_id"],
      hostname: context["node_name"],
      name: context["resource_name"] || context["pod_name"],
      ip: context["host_ip"] || context["pod_ip"],
      partition: context["partition"]
    })
  end

  defp target(artifact, context) do
    case {str(artifact["repository"]), str(artifact["tag"])} do
      {repo, tag} when is_binary(repo) and is_binary(tag) -> "#{repo}:#{tag}"
      {repo, _} when is_binary(repo) -> repo
      _ -> resource_label(context)
    end
  end

  @doc false
  def resource_label(context) do
    "#{context["resource_kind"] || "resource"}/#{context["resource_namespace"] || "cluster"}/" <>
      "#{context["resource_name"] || "unknown"}"
  end

  defp package_purl(v) do
    pick(v, ["purl", "PURL", "pkgPURL", "PkgPURL", "packagePurl", "packagePURL"]) ||
      pick(map(v["pkgIdentifier"]), ["purl", "PURL"])
  end

  defp status_id(_severity_id, 0), do: OCSF.status_success()
  defp status_id(0, _count), do: OCSF.status_other()
  defp status_id(_severity_id, _count), do: OCSF.status_failure()

  @doc """
  Deterministic RFC 9562 UUIDv7 log link matching Rust `trivy_k8s.rs`
  (`deterministic_uuid_v7_bytes(observed_ts_ms, "<observation_id>:log")`).
  """
  @spec log_uuid(String.t(), DateTime.t() | integer()) :: String.t()
  def log_uuid(observation_id, %DateTime{} = observed_at) do
    log_uuid(observation_id, DateTime.to_unix(observed_at, :millisecond))
  end

  def log_uuid(observation_id, observed_ts_ms)
      when is_binary(observation_id) and is_integer(observed_ts_ms) do
    ts_ms = clamp_ts_ms(observed_ts_ms)

    <<_high4::4, rand_a::12, _top2::2, rand_b::62, _rest::bitstring>> =
      :crypto.hash(:sha256, "#{String.downcase(observation_id)}:log")

    Ecto.UUID.load!(<<ts_ms::48-big, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

  defp clamp_ts_ms(ts) when ts < 0, do: 0
  defp clamp_ts_ms(ts) when ts > 0xFFFF_FFFF_FFFF, do: 0xFFFF_FFFF_FFFF
  defp clamp_ts_ms(ts), do: ts

  defp decode_report(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, payload} when is_map(payload) -> {:ok, payload}
      _ -> {:error, :invalid_trivy_report_json}
    end
  end

  defp decode_report(_), do: {:error, :invalid_trivy_report_json}

  defp cast_uuid(value) do
    case Ecto.UUID.cast(value || "") do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:invalid_report_key, value}}
    end
  end

  defp observed_at(ns) when is_integer(ns) and ns > 0, do: DateTime.from_unix!(ns, :nanosecond)
  defp observed_at(_), do: DateTime.utc_now()

  defp pod?(value) when is_binary(value), do: String.downcase(value) == "pod"
  defp pod?(_), do: false

  defp pick(map, keys) when is_map(map), do: Enum.find_value(keys, &str(Map.get(map, &1)))
  defp pick(_map, _keys), do: nil

  defp pick_list(map, keys) do
    Enum.find_value(keys, [], fn key -> if is_list(map[key]), do: map[key] end)
  end

  defp first(values), do: Enum.find_value(values, &str/1)

  defp str(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp str(_), do: nil

  defp int(value) when is_integer(value), do: value
  defp int(_), do: 0

  defp map(value) when is_map(value), do: value
  defp map(_), do: %{}

  defp list(value) when is_list(value), do: value
  defp list(_), do: []

  defp to_text(nil), do: ""
  defp to_text(value) when is_binary(value), do: value
  defp to_text(value), do: to_string(value)

  defp get(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
