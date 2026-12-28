defmodule ServiceRadar.Events.OcsfEventPublisherDbTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.AnalysisWorkerAlertRouter
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.Inventory.EndpointInventoryScanEvent
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "an operational event for an out-of-service device is suppressed, not published" do
    uid = insert_device!(false)
    parent = self()

    assert {:error, :suppressed} =
             OcsfEventPublisher.publish(event_attrs(uid),
               family: :observability,
               publish: fn _subject, _body, _opts ->
                 send(parent, :published)
                 :ok
               end
             )

    refute_received :published
  end

  # The test publisher sends the actual bytes to the Rust writer and loads
  # the returned binary COPY batch using this test's sandbox connection.
  test "an active device's event is stored under the id returned by the publisher" do
    uid = insert_device!(true)

    assert {:ok, event} = OcsfEventPublisher.publish(event_attrs(uid), family: :observability)

    assert %{rows: [[^uid, "device health changed", "serviceradar.test"]]} =
             Repo.query!(
               """
               SELECT device->>'uid', message, log_provider
               FROM platform.ocsf_events
               WHERE id = $1 AND time = $2
               """,
               [Ecto.UUID.dump!(event.id), event.time]
             )
  end

  test "a routed worker alert's event_id resolves to the stored Rust writer row" do
    actor = SystemActor.system(:ocsf_event_publisher_db_test)
    worker_id = "worker-db-#{System.unique_integer([:positive])}"
    routing_key = AnalysisWorkerAlertRouter.routed_alert_key(worker_id, "unhealthy")

    previous_worker = %{
      worker_id: worker_id,
      display_name: "Synthetic Detector",
      adapter: "http",
      capabilities: ["object_detection"],
      health_status: "healthy",
      health_reason: nil,
      consecutive_failures: 0,
      alert_active: false,
      alert_state: nil,
      alert_reason: nil
    }

    updated_worker = %{
      previous_worker
      | health_status: "unhealthy",
        health_reason: "http_status_503",
        consecutive_failures: 3,
        alert_active: true,
        alert_state: "unhealthy",
        alert_reason: "http_status_503"
    }

    assert :ok =
             AnalysisWorkerAlertRouter.route_transition(
               previous_worker,
               updated_worker,
               actor: actor
             )

    [alert] =
      Alert
      |> Ash.Query.for_read(:active, %{}, actor: actor)
      |> Ash.Query.filter(source_type == :event and source_id == ^routing_key)
      |> Ash.read!(actor: actor)
      |> then(fn
        %{results: alerts} -> alerts
        alerts -> alerts
      end)

    assert %{rows: [["camera.analysis.worker.alert", ^routing_key]]} =
             Repo.query!(
               """
               SELECT log_name, metadata->>'routed_alert_key'
               FROM platform.ocsf_events
               WHERE id = $1 AND time = $2
               """,
               [Ecto.UUID.dump!(alert.event_id), alert.event_time]
             )
  end

  test "a scan replayed after upgrade identifies the row stored for the original wire ID" do
    uid = insert_device!(true)
    time = ~U[2026-01-15 10:00:00.123456Z]

    scan = %{
      agent_id: "example-agent",
      scan_id: "example-scan",
      last_scan_at: time,
      state: "completed"
    }

    attrs = Map.put(event_attrs(uid), :time, time)
    original = "67bde5a0-f89e-481f-bca6-e30f4629afc2"
    id = EndpointInventoryScanEvent.id(scan, time)
    refute id == EndpointInventoryScanEvent.id(%{scan | scan_id: "other-scan"}, time)
    refute id == EndpointInventoryScanEvent.id(scan, DateTime.add(time, 1, :millisecond))

    assert {:ok, %{id: ^original}} =
             OcsfEventPublisher.publish(Map.put(attrs, :id, original), family: :inventory)

    assert_scan_event(uid, id, time)

    assert {:ok, %{id: ^id}} =
             OcsfEventPublisher.publish(Map.put(attrs, :id, id), family: :inventory)

    assert_scan_event(uid, id, time)
  end

  defp assert_scan_event(uid, id, time) do
    encoded = Ecto.UUID.dump!(id)

    assert %{rows: [[^encoded]]} =
             Repo.query!(
               """
               SELECT id FROM platform.ocsf_events
               WHERE device->>'uid' = $1 AND time = $2
               """,
               [uid, time]
             )
  end

  defp insert_device!(active?) do
    uid = "sr:publisher-test-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    Repo.insert_all("ocsf_devices", [
      %{
        uid: uid,
        type_id: 0,
        hostname: "publisher-test.example.com",
        is_available: true,
        is_active: active?,
        first_seen_time: now,
        last_seen_time: now
      }
    ])

    uid
  end

  defp event_attrs(device_uid) do
    %{
      class_uid: 1008,
      category_uid: 1,
      type_uid: 100_801,
      activity_id: 1,
      activity_name: "Health Check",
      severity_id: 2,
      severity: "Low",
      message: "device health changed",
      device: %{"uid" => device_uid},
      log_name: "device.health.changed",
      log_provider: "serviceradar.test",
      metadata: %{"source" => "test"}
    }
  end
end
