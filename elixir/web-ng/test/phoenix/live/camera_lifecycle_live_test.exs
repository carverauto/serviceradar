defmodule ServiceRadarWebNGWeb.CameraLifecycleLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Test.CameraRelayFixtures
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.CameraFleetSummary
  alias ServiceRadarWebNG.CameraRecordingSettings
  alias ServiceRadarWebNG.Devices.Restore
  alias ServiceRadarWebNG.TestSupport.CameraRelaySessionManagerStub

  # Boxed sandbox: every row below is rolled back with the test.
  @moduletag :web_ng_shared_fixture_db
  @moduletag :tmp_dir

  setup %{conn: conn, tmp_dir: directory} do
    CameraRelayFixtures.recording_recovery_gate(directory)
    admin = AshTestHelpers.admin_user_fixture()

    %{
      conn: log_in_user(conn, admin),
      scope: Scope.for_user(admin),
      system: AshTestHelpers.system_actor()
    }
  end

  test "the dashboard card counts every camera above 100, leaves retired ones out and never counts missing as available",
       %{scope: scope, system: system} do
    baseline = CameraFleetSummary.summarize(scope)
    sources = for _ <- 1..105, do: create_source!(system, %{availability_status: "available"})
    {missing, rest} = Enum.split(sources, 2)
    Enum.each(missing, &mark_missing!(&1, system))
    rest |> Enum.take(3) |> Enum.each(&({:ok, _} = Lifecycle.remove(&1.id, actor: system)))

    summary = CameraFleetSummary.summarize(scope)

    assert summary.total - baseline.total == 102
    assert summary.online - baseline.online == 100
    assert summary.missing - baseline.missing == 2
    assert summary.offline - baseline.offline == 2
  end

  test "camera pickers list a missing camera and leave a retired one out", %{scope: scope, system: system} do
    missing = system |> create_source!() |> mark_missing!(system)
    retired = create_source!(system)
    {:ok, _} = Lifecycle.remove(retired.id, actor: system)

    {:ok, listed} = CameraRecordingSettings.list_camera_sources(scope)
    listed_ids = MapSet.new(listed, & &1.id)

    assert MapSet.member?(listed_ids, missing.id)
    refute MapSet.member?(listed_ids, retired.id)
  end

  test "a stale live link to a removed camera opens no relay and shows the removed state", %{
    conn: conn,
    system: system
  } do
    route_relays_to_stub()
    source = create_source!(system, %{assigned_agent_id: "agent-invented"})
    {:ok, _} = Lifecycle.remove(source.id, actor: system)

    {:ok, detail, _html} = live(conn, ~p"/cameras/#{source.id}")
    render_async(detail)
    assert has_element?(detail, "#camera-detail-removed")
    assert has_element?(detail, "#camera-detail-removed-recordings-link")

    {:ok, workspace, _html} = live(conn, ~p"/cameras/#{source.id}/recordings?mode=live")
    render_async(workspace)
    assert has_element?(workspace, "#camera-timeline-live-removed-notice")
    assert has_element?(workspace, "#camera-header-removed-badge")

    refute_received {:open_session, _source_id, _profile_id, _opts}
  end

  test "a radar is labelled Radar on its live page and in its workspace, a camera is not", %{
    conn: conn,
    system: system
  } do
    for {kind, labelled?} <- [radar: true, camera: false] do
      source =
        Source.upsert_source!(
          %{
            device_uid: "sr:camera-kind-#{Ecto.UUID.generate()}",
            vendor: "synthetic-nvr",
            vendor_camera_id: Ecto.UUID.generate(),
            display_name: "Yard sensor",
            sensor_kind: kind
          },
          actor: system
        )

      for path <- [~p"/cameras/#{source.id}", ~p"/cameras/#{source.id}/recordings"] do
        {:ok, view, _html} = live(conn, path)
        render_async(view)
        assert has_element?(view, "[data-role='camera-radar-badge']") == labelled?, "#{kind} at #{path}"
      end
    end
  end

  test "a removed camera's recordings stay reachable and are labelled Removed", %{conn: conn, system: system} do
    source = create_source!(system)
    {:ok, _} = Lifecycle.remove(source.id, actor: system)

    {:ok, view, _html} = live(conn, ~p"/cameras/#{source.id}/recordings")

    assert has_element?(view, "#camera-recordings-removed")
    assert has_element?(view, "#camera-header-removed-badge")
    assert has_element?(view, "#camera-recordings-empty")
    refute has_element?(view, "#camera-recordings-error")
  end

  test "an operator removes a camera, sees it listed as removed, and restores it once its device is back", %{
    conn: conn,
    scope: scope,
    system: system
  } do
    device = AshTestHelpers.device_fixture()
    source = create_source!(system, %{device_uid: device.uid})

    route_relays_to_stub()
    parent = self()
    tile = "#camera-multiview-tile-link-#{source.id}"

    Application.put_env(:serviceradar_web_ng, :camera_relay_candidate_loader, fn _, _, opts ->
      if opts[:layout_count] == 8 do
        send(parent, {:opening_layout, self()})
        assert_receive :finish_layout, 5_000
      end

      [
        %{
          camera_source_id: source.id,
          stream_profile_id: Ecto.UUID.generate(),
          label: source.display_name,
          detail: "Primary stream",
          session: nil,
          error: nil
        }
      ]
    end)

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_open_result, fn _, _, _ ->
      {:ok, %ServiceRadar.Camera.RelaySession{id: Ecto.UUID.generate(), status: :opening}}
    end)

    {:ok, multiview, _html} = live(conn, ~p"/cameras")
    render_async(multiview)
    assert has_element?(multiview, tile)
    multiview |> element("#camera-multiview-layout-8") |> render_click()
    assert_receive {:opening_layout, task}, 5_000
    multiview |> element("#camera-multiview-remove-#{source.id}") |> render_click()
    send(task, :finish_layout)
    render_async(multiview)
    refute has_element?(multiview, tile)
    assert has_element?(multiview, "#flash-info", "Removed")
    assert %{retired_reason: "operator_removed"} = reload!(source, system)
    assert %Device{deleted_at: nil} = device!(device.uid, system)

    source |> reload!(system) |> transition!(:observe_retired, system)
    {:ok, _} = Device.soft_delete(device!(device.uid, system), "operator", "user-invented", actor: system)

    {:ok, removed, _html} = live(conn, ~p"/cameras/removed")
    row = "#removed_cameras-#{source.id}"
    assert has_element?(removed, "#{row}-still-reported")

    removed |> element("#{row}-restore") |> render_click()
    assert has_element?(removed, "#flash-error", "device is deleted")
    assert %{retired_reason: "operator_removed"} = reload!(source, system)

    :ok = DevicePubSub.subscribe()
    assert :ok = Restore.restore(scope, device.uid)
    device_uid = device.uid
    assert_receive {:device_updated, ^device_uid, %Device{deleted_at: nil}}
    assert %{retired_reason: "operator_removed"} = reload!(source, system)

    removed |> element("#{row}-restore") |> render_click()
    assert has_element?(removed, "#flash-info", "Restored")
    refute has_element?(removed, row)
    assert %{retired_at: nil, lifecycle_state: :active} = reload!(source, system)

    multiview |> element("#camera-multiview-layout-2") |> render_click()
    render_async(multiview)
    assert has_element?(multiview, tile)
  end

  defp create_source!(system, attrs \\ %{}) do
    %{
      device_uid: "sr:camera-lifecycle-#{Ecto.UUID.generate()}",
      vendor: "synthetic-nvr",
      vendor_camera_id: Ecto.UUID.generate(),
      display_name: "Gate camera #{System.unique_integer([:positive])}"
    }
    |> Map.merge(attrs)
    |> Source.create_source!(actor: system)
  end

  defp mark_missing!(source, system), do: transition!(source, :mark_missing, system)

  defp transition!(source, action, system) do
    source
    |> Ash.Changeset.for_update(action, %{changed_by: "test-invented", at: DateTime.utc_now()}, actor: system)
    |> Ash.update!()
  end

  defp reload!(source, system), do: Ash.get!(Source, source.id, actor: system, load: [:lifecycle_state])

  defp device!(uid, system) do
    {:ok, device} = Device.get_by_uid(uid, true, actor: system)
    device
  end

  defp route_relays_to_stub do
    for key <- [
          :camera_relay_session_manager,
          :camera_relay_session_manager_test_pid,
          :camera_relay_session_manager_open_result,
          :camera_relay_candidate_loader
        ] do
      previous = Application.fetch_env(:serviceradar_web_ng, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:serviceradar_web_ng, key, value)
          :error -> Application.delete_env(:serviceradar_web_ng, key)
        end
      end)
    end

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager, CameraRelaySessionManagerStub)
    Application.put_env(:serviceradar_web_ng, :camera_relay_session_manager_test_pid, self())
  end
end
