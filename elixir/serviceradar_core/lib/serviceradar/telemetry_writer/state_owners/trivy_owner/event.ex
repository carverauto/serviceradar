defmodule ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.Event do
  @moduledoc false

  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows

  def build(payload, context, input) do
    %{severity_id: severity_id, count: count, subject: subject, observation_id: event_uuid} =
      input

    severity_text = severity_id |> OCSF.severity_name() |> String.upcase()
    status_id = ReportRows.status_id(severity_id, count)
    message = event_message(payload, context, count, severity_text)
    agent_id = context["agent_id"]
    device_uid = context["device_uid"]

    metadata =
      payload
      |> build_event_metadata(subject, context)
      |> Map.put("finding_info", build_finding_info(payload, context, event_uuid, message))
      |> Map.put("security_signal", %{
        "source" => "trivy",
        "finding_uid" => finding_uid(payload, event_uuid)
      })
      |> Map.put("service_radar", %{
        "promotion" => "trivy_priority_auto",
        "source_type" => "trivy",
        "finding_uid" => finding_uid(payload, event_uuid),
        "agent_id" => agent_id,
        "device_uid" => device_uid,
        "device_hostname" => context["node_name"],
        "device_ip" => context["host_ip"],
        "pod_name" => context["pod_name"],
        "pod_uid" => context["pod_uid"],
        "pod_ip" => context["pod_ip"],
        "namespace" => context["pod_namespace"] || context["resource_namespace"],
        "resource_kind" => context["resource_kind"],
        "resource_name" => context["resource_name"]
      })

    src_endpoint =
      if is_binary(context["pod_ip"]) and context["pod_ip"] != "" do
        OCSF.build_endpoint(ip: context["pod_ip"], name: context["pod_name"])
      else
        %{}
      end

    class_uid = trivy_finding_class_uid(payload, context)

    %{
      id: input.id,
      time: event_time(payload, input.time),
      class_uid: class_uid,
      category_uid: OCSF.category_findings(),
      type_uid: OCSF.type_uid(class_uid, OCSF.activity_finding_create()),
      activity_id: OCSF.activity_finding_create(),
      activity_name: OCSF.finding_activity_name(OCSF.activity_finding_create()),
      severity_id: severity_id,
      severity: OCSF.severity_name(severity_id),
      message: message,
      status_id: status_id,
      status: OCSF.status_name(status_id),
      status_code: nil,
      status_detail: nil,
      metadata: metadata,
      observables: build_observables(payload, context),
      trace_id: nil,
      span_id: nil,
      actor: build_actor(payload),
      device: build_device(payload, context, device_uid),
      src_endpoint: src_endpoint,
      dst_endpoint: %{},
      log_name: subject,
      log_provider: "trivy",
      log_level: severity_text,
      log_version: "1.0",
      unmapped: payload,
      raw_data: Jason.encode!(payload),
      created_at: DateTime.utc_now()
    }
  end

  # A transition ID includes the exact ISO 8601 rendering. Preserve a
  # matching source timestamp's precision when the writer normalized it.
  defp event_time(payload, observed) do
    timestamp =
      str(payload["observed_at"]) || str(get_in(payload, ["report", "report", "updateTimestamp"]))

    with true <- is_binary(timestamp),
         {:ok, original, _} <- DateTime.from_iso8601(timestamp),
         :eq <- DateTime.compare(original, observed) do
      original
    else
      _ -> observed
    end
  end

  defp event_message(payload, context, findings, severity_text) do
    report_kind = str(payload["report_kind"]) || "TrivyReport"
    resource = ReportRows.resource_label(context)

    if findings == 0 do
      "#{report_kind} for #{resource}: no findings"
    else
      "#{report_kind} for #{resource}: #{findings} findings (#{severity_text})"
    end
  end

  defp build_event_metadata(payload, subject, context) do
    report = map(payload["report"])

    %{
      "version" => "1.9.0-dev",
      "product" => %{
        "name" => "Trivy",
        "vendor_name" => "Aqua Security"
      },
      "source" => "trivy",
      "subject" => subject,
      "event_id" => str(payload["event_id"]),
      "report_kind" => str(payload["report_kind"]),
      "api_version" => str(payload["api_version"]),
      "cluster_id" => str(payload["cluster_id"]),
      "namespace" => str(payload["namespace"]),
      "name" => str(payload["name"]),
      "uid" => str(payload["uid"]),
      "resource_version" => str(payload["resource_version"]),
      "owner_ref" => map(payload["owner_ref"]),
      "summary" => map(payload["summary"]),
      "correlation" => map(payload["correlation"]),
      "resource" => ReportRows.resource_label(context),
      "report_metadata" => map(report["metadata"])
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp build_finding_info(payload, context, event_uuid, message) do
    uid = finding_uid(payload, event_uuid)

    %{
      "uid" => uid,
      "group_uid" => uid,
      "title" => message,
      "source" => "trivy",
      "dimensions" =>
        %{}
        |> maybe_put("report_kind", str(payload["report_kind"]))
        |> maybe_put("cluster_id", str(payload["cluster_id"]))
        |> maybe_put("namespace", context["resource_namespace"])
        |> maybe_put("resource_kind", context["resource_kind"])
        |> maybe_put("resource_name", context["resource_name"])
        |> maybe_put("pod_name", context["pod_name"])
        |> maybe_put("pod_uid", context["pod_uid"])
        |> maybe_put("node_name", context["node_name"])
    }
  end

  defp finding_uid(payload, event_uuid) do
    str(payload["event_id"]) ||
      str(payload["uid"]) ||
      event_uuid
  end

  defp trivy_finding_class_uid(payload, context) do
    kind =
      payload
      |> Map.get("report_kind")
      |> str()
      |> case do
        nil -> ""
        value -> String.downcase(value)
      end

    resource_kind =
      context
      |> Map.get("resource_kind")
      |> str()
      |> case do
        nil -> ""
        value -> String.downcase(value)
      end

    cond do
      String.contains?(kind, "config") or String.contains?(kind, "rbac") ->
        OCSF.class_compliance_finding()

      String.contains?(kind, "infra") or String.contains?(kind, "exposed") or
          String.contains?(resource_kind, "exposed") ->
        OCSF.class_application_security_posture_finding()

      true ->
        OCSF.class_vulnerability_finding()
    end
  end

  defp build_observables(payload, context) do
    artifact = map(get_in(payload, ["report", "report", "artifact"]))

    Enum.reject(
      [
        maybe_observable(context["pod_ip"], "IP Address", 2),
        maybe_observable(context["pod_name"], "Kubernetes Pod", 99),
        maybe_observable(ReportRows.resource_label(context), "Resource", 99),
        maybe_observable(
          str(artifact["repository"]),
          "Image Repository",
          99
        ),
        maybe_observable(str(payload["uid"]), "Kubernetes UID", 99)
      ],
      &is_nil/1
    )
  end

  defp build_actor(payload) do
    scanner = map(get_in(payload, ["report", "report", "scanner"]))

    OCSF.build_actor(
      app_name: str(scanner["name"]) || "trivy",
      app_ver: str(scanner["version"])
    )
  end

  defp build_device(_payload, context, device_uid) do
    hostname = context["node_name"]

    uid =
      device_uid ||
        hostname ||
        context["host_ip"] ||
        context["resource_name"]

    OCSF.build_device(
      uid: uid,
      name: hostname || context["resource_name"] || context["pod_name"],
      hostname: hostname,
      ip: context["host_ip"] || context["pod_ip"]
    )
  end

  defp maybe_observable(nil, _type, _type_id), do: nil
  defp maybe_observable(value, type, type_id), do: OCSF.build_observable(value, type, type_id)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp str(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp str(_), do: nil

  defp map(value) when is_map(value), do: value
  defp map(_), do: %{}
end
