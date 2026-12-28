defmodule ServiceRadar.TelemetryWriter.TrivyEventTest do
  use ServiceRadar.DataCase, async: true

  import ServiceRadar.TestSupport.TrivyReportFixtures

  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows

  setup do
    key = Ecto.UUID.generate()
    input = scan(key, 1, 5)
    assert {:ok, report} = TelemetryFields.decode(input.report_fields)
    %{key: key, report: report, input: input}
  end

  test "maps writer fields and correlation into an OCSF finding", %{
    key: key,
    input: input,
    report: report
  } do
    row = transition(report, key, 5, 1)
    assert {:ok, _} = Ecto.UUID.cast(row.id)
    assert row.id == TrivyOwner.transition_event_id(key, "s5:n1", report["observed_at"])
    assert row.class_uid == 2002
    assert row.category_uid == 2
    assert row.activity_id == 1
    assert row.type_uid == 200_201
    assert row.activity_name == "Create"
    assert row.severity_id == 5
    assert row.severity == "Critical"
    assert row.status_id == 2
    assert row.status == "Failure"
    assert row.log_provider == "trivy"
    assert row.log_name == "trivy.report.vulnerability"
    assert row.log_level == "CRITICAL"
    assert row.metadata["report_kind"] == "VulnerabilityReport"
    assert row.metadata["version"] == "1.9.0-dev"
    assert row.metadata["product"]["name"] == "Trivy"
    assert row.metadata["resource"] == input.resource_name

    info = row.metadata["finding_info"]
    assert info["uid"] == input.observation_id
    assert info["group_uid"] == info["uid"]
    assert info["title"] == row.message
    assert info["source"] == "trivy"
    assert info["dimensions"]["resource_kind"] == "Pod"
    assert info["dimensions"]["resource_name"] == input.resource_name
    assert row.metadata["security_signal"]["finding_uid"] == info["uid"]
    metadata = row.metadata["service_radar"]
    assert metadata["source_log_id"] == ReportRows.log_uuid(input.observation_id, row.time)
    assert metadata["source_type"] == "trivy"
    assert metadata["agent_id"] == nil
    assert metadata["finding_uid"] == info["uid"]
    assert metadata["device_hostname"] == report["correlation"]["node_name"]
    assert metadata["pod_uid"] == "pod-#{key}"
    assert row.src_endpoint[:ip] == "192.0.2.33"
    assert row.device[:uid] == report["correlation"]["node_name"]
    assert row.device[:name] == row.device[:uid]
    assert row.device[:hostname] == row.device[:uid]
    assert row.unmapped == report
    assert Jason.decode!(row.raw_data) == report
    assert DateTime.to_unix(row.time, :nanosecond) == input.observed_at_ns
  end

  test "trusts the state input for severity and count rather than recomputing the summary", %{
    key: key,
    report: report
  } do
    report = report |> Map.delete("summary") |> Map.delete("report")
    row = transition(report, key, 4, 7)
    assert row.severity_id == 4
    assert row.severity == "High"
    assert row.message =~ "7 findings (HIGH)"
    assert row.status == "Failure"
  end

  test "uses the stored observation time when the field list lacks a timestamp", %{
    key: key,
    report: report,
    input: input
  } do
    payload = Map.put(input, :report, Map.delete(report, "observed_at"))
    row = TrivyOwner.build_transition_event(payload, key, :new, nil, "s5:n1")
    assert DateTime.to_unix(row.time, :nanosecond) == input.observed_at_ns

    assert row.metadata["service_radar"]["source_log_id"] ==
             ReportRows.log_uuid(input.observation_id, row.time)
  end

  test "preserves explicit canonical device uid and agent id", %{key: key, report: report} do
    uid = "sr:#{Ecto.UUID.generate()}"
    agent = "agent-#{key}"

    report =
      update_in(
        report["correlation"],
        &Map.merge(&1, %{"agent_id" => agent, "device_uid" => uid})
      )

    row = transition(report, key, 5, 1)
    assert row.metadata["service_radar"]["device_uid"] == uid
    assert row.metadata["service_radar"]["agent_id"] == agent
    assert row.metadata["service_radar"]["device_hostname"] == report["correlation"]["node_name"]
    assert row.device[:uid] == uid
    assert row.device[:hostname] == report["correlation"]["node_name"]
  end

  test "does not treat a Kubernetes resource uid as a device uid", %{key: key, report: report} do
    row = transition(report, key, 5, 1)
    assert row.device[:uid] == report["correlation"]["node_name"]
    refute row.metadata["service_radar"]["device_uid"] == report["uid"]
  end

  test "classifies audit, infrastructure and exposed secret reports as findings", %{
    key: key,
    report: report
  } do
    for {kind, class} <- [
          {"ConfigAuditReport", OCSF.class_compliance_finding()},
          {"RbacAssessmentReport", OCSF.class_compliance_finding()},
          {"InfraAssessmentReport", OCSF.class_application_security_posture_finding()},
          {"ExposedSecretReport", OCSF.class_application_security_posture_finding()}
        ] do
      row = transition(Map.put(report, "report_kind", kind), key, 5, 1)
      assert row.class_uid == class
      assert row.type_uid == OCSF.type_uid(class, row.activity_id)
    end
  end
end
