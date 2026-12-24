defmodule ServiceRadarWebNGWeb.CameraLive.LivePauseAndOverlaysTest do
  @moduledoc """
  Verifies server-side live pause/resume overlay behavior, lifecycle resets,
  and non-nested pausable/fullscreen player markup on single-camera views.
  """

  use ExUnit.Case, async: false

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Camera.RecordingEventClips
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.TestSupport.CameraPtzSessionStub
  alias ServiceRadarWebNGWeb.CameraLive.Recordings
  alias ServiceRadarWebNGWeb.CameraLive.RecordingsComponents
  alias ServiceRadarWebNGWeb.CameraRelayRecovery
  alias ServiceRadarWebNGWeb.CameraStillComponents

  @moduletag :db_free

  @camera_id "00000000-0000-4000-8000-000000000c01"
  @other_camera_id "00000000-0000-4000-8000-000000000c02"
  @user_id "00000000-0000-4000-8000-000000000c99"

  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    :ok
  end

  setup do
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    permissions = MapSet.new(["devices.cameras.view", "devices.cameras.recordings.view"])
    Cache.put(@user_id, %AuthorizationContext{permissions: permissions})
    on_exit(fn -> Cache.invalidate(@user_id) end)

    user = %{id: @user_id, email: "operator@example.com", timezone: "Etc/UTC"}
    %{scope: %Scope{user: user, permissions: permissions}}
  end

  test "pausing live mode freezes overlay pill expiration and suppresses new rows until resume", %{scope: scope} do
    page = open(scope, @camera_id, "live")
    now_iso = DateTime.to_iso8601(DateTime.utc_now())

    row1 = pos_row("evt-live-1", @camera_id, "Sale · lane 1", now_iso)
    {:noreply, page} = Recordings.handle_info({:ocsf_event_rows, [row1]}, page)
    assert Enum.map(page.assigns.live_overlay_labels, & &1.id) == ["evt-live-1"]

    # Pause live stream: expiration message and newly arriving rows must not alter frozen pills.
    page = event(page, "camera_live_pause_changed", %{"paused" => true})
    assert page.assigns.live_paused? == true

    {:noreply, page} = Recordings.handle_info({:expire_live_overlay_label, "evt-live-1"}, page)
    assert Enum.map(page.assigns.live_overlay_labels, & &1.id) == ["evt-live-1"]

    row2 = pos_row("evt-live-2", @camera_id, "Refund · lane 1", now_iso)
    {:noreply, page} = Recordings.handle_info({:ocsf_event_rows, [row2]}, page)
    assert Enum.map(page.assigns.live_overlay_labels, & &1.id) == ["evt-live-1"]

    # Resume live stream: reschedules expiration and allows expiry again.
    page = event(page, "camera_live_pause_changed", %{"paused" => false})
    assert page.assigns.live_paused? == false

    {:noreply, page} = Recordings.handle_info({:expire_live_overlay_label, "evt-live-1"}, page)
    assert page.assigns.live_overlay_labels == []
  end

  test "ignores out-of-band pause outside live mode and resets pause state on lifecycle transitions", %{scope: scope} do
    # Stale paused=true arriving in timeline mode must not poison live_paused?.
    timeline_page = open(scope, @camera_id, "timeline")
    assert timeline_page.assigns.live_mode? == false
    timeline_page = event(timeline_page, "camera_live_pause_changed", %{"paused" => true})
    assert timeline_page.assigns.live_paused? == false

    now_iso = DateTime.to_iso8601(DateTime.utc_now())

    transitions = [
      &event(&1, "exit_live_mode", %{}),
      &event(&1, "switch_recordings_mode", %{"mode" => "timeline"}),
      &event(&1, "switch_recordings_mode", %{"mode" => "published"}),
      &params(&1, @other_camera_id, "live")
    ]

    for transition <- transitions do
      page = open(scope, @camera_id, "live")
      row = pos_row("evt-reset-#{System.unique_integer([:positive])}", @camera_id, "POS Void", now_iso)
      {:noreply, page} = Recordings.handle_info({:ocsf_event_rows, [row]}, page)
      page = event(page, "camera_live_pause_changed", %{"paused" => true})
      assert page.assigns.live_paused? == true
      assert length(page.assigns.live_overlay_labels) == 1

      next_page = transition.(page)
      assert next_page.assigns.live_paused? == false
      assert next_page.assigns.live_overlay_labels == []
    end
  end

  test "a relay that recovery replaces plays live without the old overlay labels", %{scope: scope} do
    page = open(scope, @camera_id, "live")
    ended = live_tile("relay-session-ended")
    page = assign(page, live_tile: ended)

    row = pos_row("evt-before-recovery", @camera_id, "POS Sale", DateTime.to_iso8601(DateTime.utc_now()))
    {:noreply, page} = Recordings.handle_info({:ocsf_event_rows, [row]}, page)
    page = event(page, "camera_live_pause_changed", %{"paused" => true})
    assert page.assigns.live_paused? == true
    assert length(page.assigns.live_overlay_labels) == 1

    answer = {ended, live_tile("relay-session-recovered")}

    {:halt, page} =
      Lifecycle.handle_async({CameraRelayRecovery, make_ref()}, {:ok, [answer]}, page)

    assert page.assigns.live_tile.session.id == "relay-session-recovered"
    assert page.assigns.live_paused? == false
    assert page.assigns.live_overlay_labels == []
  end

  defp live_tile(session_id) do
    %{
      camera_source_id: @camera_id,
      label: "Synthetic Checkout Camera",
      detail: "Primary stream",
      session: %{id: session_id, status: :active, media_ingest_id: "ingest-1", viewer_count: 1},
      error: nil
    }
  end

  test "renders pausable live player with sibling fullscreen button and bottom-left paused indicator", %{scope: scope} do
    page = open(scope, @camera_id, "live")

    session = %{
      id: "relay-session-1",
      status: :active,
      media_ingest_id: "ingest-1",
      viewer_count: 1
    }

    recordings_html =
      (&RecordingsComponents.recordings/1)
      |> render_component(
        source: page.assigns.source,
        items: [],
        timezone: "Etc/UTC",
        mode: :timeline,
        live_mode?: true,
        live_tile: %{
          camera_source_id: @camera_id,
          label: "Synthetic Checkout Camera",
          detail: "Primary stream",
          session: session,
          error: nil
        },
        live_overlay_labels: [%{id: "ov-1", label: "POS Sale · Lane 1"}]
      )
      |> LazyHTML.from_fragment()

    assert recordings_html |> LazyHTML.query("[phx-hook=CameraRelayStatusStream]") |> LazyHTML.attribute("data-pausable") ==
             ["true"]

    assert recordings_html
           |> LazyHTML.query("[phx-hook=CameraRelayStatusStream]")
           |> LazyHTML.attribute("data-notify-pause-change") == ["true"]

    assert recordings_html
           |> LazyHTML.query("[data-role=relay-pause-surface]")
           |> LazyHTML.attribute("role") == ["button"]

    # Fullscreen button must not be nested inside role="button" pause surface.
    assert recordings_html |> LazyHTML.query("[role=button] button[data-role=live-fullscreen]") |> Enum.to_list() == []

    assert recordings_html
           |> LazyHTML.query(".sr-camera-relay-frame > button[data-role=live-fullscreen]")
           |> Enum.count() == 1

    assert recordings_html |> LazyHTML.query("[data-role=live-paused-indicator]") |> LazyHTML.text() =~
             "Paused · Click to resume"

    assert recordings_html |> LazyHTML.query("#camera-live-overlay-ov-1") |> LazyHTML.text() =~ "POS Sale · Lane 1"

    show_html =
      (&CameraStillComponents.camera_stage/1)
      |> render_component(
        id_prefix: "camera-detail",
        tile: %{camera_source_id: @camera_id, session: session, error: nil},
        timezone: "Etc/UTC",
        fullscreen: true,
        pausable: true
      )
      |> LazyHTML.from_fragment()

    assert show_html |> LazyHTML.query("[phx-hook=CameraRelayStatusStream]") |> LazyHTML.attribute("data-pausable") ==
             ["true"]

    assert show_html |> LazyHTML.query("[role=button] button[data-role=live-fullscreen]") |> Enum.to_list() == []
  end

  defp pos_row(id, camera_id, label, time_iso) do
    %{
      "id" => id,
      "time" => time_iso,
      "log_provider" => "vantage_pos",
      "activity_name" => label,
      "device" => %{"uid" => camera_id},
      "metadata" => %{"camera_source_id" => camera_id, "timed_label" => label}
    }
  end

  defp open(scope, camera_id, mode) do
    socket =
      assign(
        %Socket{
          endpoint: ServiceRadarWebNGWeb.Endpoint,
          transport_pid: self(),
          private: %{lifecycle: %Lifecycle{}, live_temp: %{}},
          assigns: %{__changed__: %{}, flash: %{}}
        },
        current_scope: scope,
        recordings_deps: recordings_deps(),
        recording_refresh_interval_ms: 0,
        ptz_deps: %{
          session: CameraPtzSessionStub,
          can_move?: fn _scope, _camera_id -> {:ok, false} end,
          find_agent: fn _agent_id -> {:error, :not_found} end
        }
      )

    {:ok, page} = Recordings.mount(%{"camera_source_id" => camera_id}, %{}, socket)
    params(page, camera_id, mode)
  end

  defp params(page, camera_id, mode) do
    path = "/cameras/#{camera_id}/recordings?mode=#{mode}"
    {:noreply, page} = Recordings.handle_params(%{"camera_source_id" => camera_id, "mode" => mode}, path, page)
    page
  end

  defp event(page, name, params) do
    {:noreply, page} = Recordings.handle_event(name, params, page)
    page
  end

  defp recordings_deps do
    %{
      authorize_timeline_view: fn socket ->
        {:ok, socket.assigns.current_scope, source(socket.assigns.camera_source_id)}
      end,
      has_timeline_data?: fn _id, _scope -> true end,
      coverage: fn id, params, _scope -> {:ok, coverage(id, params)} end,
      list_relay_profiles: fn _scope, _id -> [] end,
      list_holds: fn _id, _scope -> {:ok, []} end,
      list_event_clips: fn _id, params, _scope ->
        {:ok, [] |> RecordingEventClips.paginate_clips(params) |> Map.put(:markers, [])}
      end,
      list_cameras: fn _scope, _opts ->
        {:ok, %{cameras: [], total_count: 0, page: 1, per_page: 20, total_pages: 1}}
      end,
      list_window_overlays: fn _id, _from_us, _to_us, _profile_id, _scope -> [] end,
      get_frame_overlay: fn _id, _frame_id, _scope -> [] end,
      open_source_preview: fn _scope, id, _opts ->
        %{camera_source_id: id, label: "Camera", detail: "High", session: nil, error: "No live relay available"}
      end,
      subscribe: fn _id -> :ok end,
      unsubscribe: fn _id -> :ok end
    }
  end

  defp source(id) do
    %{
      id: id,
      device_uid: "sr:synthetic-cam-#{id}",
      display_name: "Synthetic Checkout Camera",
      assigned_agent_id: "agent-example",
      discovery_assignment_id: "assignment-example",
      ptz_capabilities: %{},
      retired_at: nil,
      missing_since: nil
    }
  end

  defp coverage(id, params) do
    %{
      camera_source_id: id,
      from_us: params.from_us,
      to_us: params.to_us,
      buckets: [],
      blocks: [],
      gaps: [],
      holds: [],
      reanchors: [],
      time_basis: "received",
      time_uncertainty: "unmeasured",
      scheduled_continuous?: true,
      continuous_recording_active?: false
    }
  end
end
