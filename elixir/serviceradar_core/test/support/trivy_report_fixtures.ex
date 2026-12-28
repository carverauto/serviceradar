defmodule ServiceRadar.TestSupport.TrivyReportFixtures do
  @moduledoc false

  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.Wire.TrivyReportInput

  def scan(key, minute, severity, options \\ []) do
    observation = Ecto.UUID.generate()
    time = DateTime.shift(~U[2031-01-01 12:00:00Z], minute: minute)
    count = Keyword.get(options, :count, 1)

    label =
      Map.fetch!(
        %{0 => "unknown", 2 => "low", 3 => "medium", 4 => "high", 5 => "critical"},
        severity
      )

    name = "example-#{key}"

    context =
      Map.merge(
        %{
          "resource_name" => name,
          "resource_namespace" => "example",
          "resource_kind" => "Pod",
          "node_name" => "worker-#{key}.example.org",
          "pod_uid" => "pod-#{key}",
          "pod_ip" => "192.0.2.33",
          "host_ip" => "198.51.100.27",
          "container_name" => "worker"
        },
        Keyword.get(options, :correlation, %{})
      )

    report = %{
      "event_id" => observation,
      "report_kind" => "VulnerabilityReport",
      "cluster_id" => "cluster-#{key}",
      "namespace" => "example",
      "uid" => "resource-#{key}",
      "name" => name,
      "observed_at" => DateTime.to_iso8601(time),
      "correlation" => context,
      "summary" => %{"#{label}Count" => count},
      "report" => %{
        "report" => %{
          "scanner" => %{"name" => "Trivy", "version" => "0.0.1"},
          "artifact" => %{
            "repository" => "example/worker",
            "tag" => "v1",
            "digest" => "sha256:example"
          },
          "vulnerabilities" => List.duplicate(vulnerability(label, options), count)
        }
      }
    }

    %TrivyReportInput{
      report_key: key,
      observation_id: observation,
      cluster_id: report["cluster_id"],
      report_kind: report["report_kind"],
      namespace: report["namespace"],
      resource_name: name,
      resource_kind: "Pod",
      max_severity: String.capitalize(label),
      observed_at_ns: DateTime.to_unix(time, :nanosecond),
      finding_count: count,
      severity_id: severity,
      report_fields: TelemetryFields.encode!(report)
    }
  end

  defp vulnerability(label, options) do
    %{
      "vulnerabilityID" => "EXAMPLE-101",
      "title" => "Example library needs an update",
      "severity" => String.upcase(label),
      "pkgName" => "libexample",
      "pkgPURL" => "pkg:generic/libexample@1",
      "installedVersion" => "1",
      "fixedVersion" => Keyword.get(options, :fix, "2"),
      "description" => "Example advisory",
      "references" => ["https://example.org/example-101"]
    }
  end

  def transition(report, key, severity, count) do
    event_time = DateTime.from_iso8601(report["observed_at"])
    {:ok, observed, _} = event_time

    payload = %{
      report: report,
      report_key: key,
      report_kind: report["report_kind"],
      observation_id: report["event_id"],
      observed_at_ns: DateTime.to_unix(observed, :nanosecond),
      severity_id: severity,
      finding_count: count,
      resource_name: get_in(report, ["correlation", "resource_name"])
    }

    TrivyOwner.build_transition_event(
      payload,
      key,
      :new,
      nil,
      TrivyOwner.promoted_digest(severity, count),
      "trivy.report.vulnerability"
    )
  end

  def options do
    owner = self()

    [
      envelope: %{source_subject: "trivy.report.vulnerability"},
      publish_transition_fn: fn subject, event ->
        send(owner, {:published, subject, event})
        {:ok, :puback}
      end
    ]
  end
end
