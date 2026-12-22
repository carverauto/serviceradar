defmodule ServiceRadar.Audit.AuditEventRelayTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Audit.AuditEventRelay

  @moduletag :db_free

  test "build_scope_payload emits a sorted full snapshot with camera.recording.blocks.v1 when enabled" do
    doc = AuditEventRelay.build_scope_payload(["recording.policies", "recording.holds"], true)
    assert doc["schema_version"] == 1

    assert doc["sources"] == [
             "camera.recording.blocks.v1",
             "recording.holds",
             "recording.policies"
           ]

    assert is_binary(doc["generated_at"])

    doc_no_rec = AuditEventRelay.build_scope_payload(["recording.holds"], false)
    assert doc_no_rec["sources"] == ["recording.holds"]
  end

  test "build_capture_status_payload maps pg_trigger states, unknown sources, and backlog fields" do
    rows = [
      {"recording.holds", true, "O"},
      {"recording.policies", true, "D"},
      {"recording.access", false, "O"}
    ]

    status = AuditEventRelay.build_capture_status_payload(rows, ["recording.nonexistent"], 7, 42)
    assert status["oss_outbox_depth"] == 7
    assert status["oss_oldest_row_age_secs"] == 42
    assert is_binary(status["reported_at"])

    assert status["sources"]["recording.holds"]["trigger_state"] == "enabled"
    assert status["sources"]["recording.holds"]["last_error"] == nil
    assert status["sources"]["recording.policies"]["trigger_state"] == "disabled"
    assert status["sources"]["recording.access"]["trigger_state"] == "disabled"
    assert status["sources"]["recording.nonexistent"]["trigger_state"] == "missing"
    assert status["sources"]["recording.nonexistent"]["last_error"] =~ "unknown"
  end

  test "build_retention_purge_payload produces a valid summary envelope" do
    cutoff = ~U[2026-06-01 00:00:00Z]
    doc = AuditEventRelay.build_retention_purge_payload("api_events", 123, cutoff, "retention")
    assert doc["source_table"] == "api_events"
    assert doc["purged_count"] == 123
    assert doc["cutoff_timestamp"] == "2026-06-01T00:00:00Z"
    assert doc["actor_id"] == "retention"
    assert is_binary(doc["purge_id"])
    assert is_binary(doc["occurred_at"])
  end

  test "ensure_stream creates AUDIT_CHANGE_EVENTS and refuses foreign stream conflicts" do
    parent = self()

    create_api = fn
      "$JS.API.STREAM.INFO.AUDIT_CHANGE_EVENTS", "" ->
        {:ok, %{"error" => %{"code" => 404, "err_code" => 10_059}}}

      "$JS.API.STREAM.CREATE.AUDIT_CHANGE_EVENTS", body ->
        send(parent, {:created, Jason.decode!(body)})
        {:ok, %{"config" => %{"name" => "AUDIT_CHANGE_EVENTS"}}}
    end

    assert :ok =
             AuditEventRelay.ensure_stream(
               api_request: create_api,
               max_bytes: 67_108_864,
               replicas: 1,
               max_age_seconds: 86_400
             )

    assert_received {:created, created}
    assert created["name"] == "AUDIT_CHANGE_EVENTS"

    assert created["subjects"] == [
             "audit.changes.v1.>",
             "audit.scope.v1",
             "audit.capture.v1.status"
           ]

    assert created["metadata"] == %{"serviceradar.owner" => "core-elx"}

    foreign_api = fn "$JS.API.STREAM.INFO.AUDIT_CHANGE_EVENTS", "" ->
      {:ok,
       %{
         "config" => %{
           "name" => "AUDIT_CHANGE_EVENTS",
           "subjects" => ["audit.changes.v1.>"],
           "storage" => "file",
           "retention" => "limits",
           "metadata" => %{"serviceradar.owner" => "other"}
         }
       }}
    end

    assert {:error, :stream_config_conflict} =
             AuditEventRelay.ensure_stream(
               api_request: foreign_api,
               max_bytes: 67_108_864,
               replicas: 1
             )
  end
end
