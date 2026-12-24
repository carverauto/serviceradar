defmodule ServiceRadarWebNGWeb.CameraLive.PtzLivePageTest do
  @moduledoc "When the live camera page offers, keeps and gives up control of a camera."
  use ExUnit.Case, async: false

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Camera.RecordingEventClips
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.TestSupport.CameraPtzSessionStub
  alias ServiceRadarWebNGWeb.CameraLive.Recordings
  alias ServiceRadarWebNGWeb.CameraLive.RecordingsComponents

  @moduletag :db_free

  @camera_id "00000000-0000-4000-8000-000000000b01"
  @other_camera_id "00000000-0000-4000-8000-000000000b02"
  @user_id "00000000-0000-4000-8000-000000000b99"
  @move %{"hold_id" => "hold-1", "pan" => 50, "tilt" => 0, "zoom" => 0}

  # A connected camera page hears of agents that come back.
  setup_all do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    :ok
  end

  setup do
    if !Process.whereis(Cache), do: start_supervised!(Cache)
    permissions = MapSet.new(["devices.cameras.view", "devices.cameras.recordings.view"])
    # The cached context holds what the scope carries, so no lookup reaches the database.
    Cache.put(@user_id, %AuthorizationContext{permissions: permissions})
    on_exit(fn -> Cache.invalidate(@user_id) end)

    user = %{id: @user_id, email: "operator@example.com", timezone: "Etc/UTC"}
    %{scope: %Scope{user: user, permissions: permissions}}
  end

  test "a page that is not connected yet offers no controls and asks nothing", %{scope: scope} do
    page = open(scope, @camera_id, "live", nil)
    assert page.assigns.live_mode?
    assert page.assigns.ptz == nil
    refute_received {:ptz, _call}
  end

  test "live mode offers control without taking it, and leaving the camera gives it up", %{scope: scope} do
    leave = [
      &event(&1, "exit_live_mode", %{}),
      &event(&1, "switch_recordings_mode", %{"mode" => "timeline"}),
      &event(&1, "jump_timeline_to", %{"jump_at" => "2100-01-01T12:00"}),
      &params(&1, @other_camera_id, "timeline")
    ]

    for leave <- leave do
      page = open(scope, @camera_id, "live")
      assert %{camera_source_id: @camera_id, session: nil} = page.assigns.ptz
      refute_received {:ptz, {:open, _id}}

      page = event(page, "ptz_move", @move)
      assert_received {:ptz, {:open, @camera_id}}

      page = leave.(page)
      assert_received {:ptz, :release}
      assert page.assigns.ptz == nil
    end
  end

  test "switching to another camera's live view releases the first and offers the second", %{scope: scope} do
    page = scope |> open(@camera_id, "live") |> event("ptz_move", @move) |> params(@other_camera_id, "live")
    assert_received {:ptz, :release}
    assert %{camera_source_id: @other_camera_id, session: nil} = page.assigns.ptz
  end

  test "the page's timeline reads wait while a control is pressed", %{scope: scope} do
    page = scope |> open(@camera_id, "live") |> event("ptz_move", @move)
    flush_coverage()

    token = make_ref()
    page = refresh(page, token)
    refute_received {:coverage, _id}

    page |> event("ptz_stop", %{}) |> refresh(token)
    assert_received {:coverage, @camera_id}
  end

  test "losing access to the camera during a refresh releases control and removes the pad", %{scope: scope} do
    page = scope |> open(@camera_id, "live") |> event("ptz_take", %{})
    assert_received {:ptz, {:open, @camera_id}}
    assert is_pid(page.assigns.ptz.session)

    denied = %{page.assigns.recordings_deps | authorize_timeline_view: fn _socket -> {:error, :forbidden} end}
    page = page |> assign(recordings_deps: denied) |> refresh(make_ref())

    assert_received {:ptz, :release}
    assert page.assigns.source == nil
    assert page.assigns.ptz == nil
  end

  test "the pad is on the stage that is shown full screen, outside the player", %{scope: scope} do
    page = open(scope, @camera_id, "live")

    html =
      (&RecordingsComponents.recordings/1)
      |> render_component(
        source: page.assigns.source,
        items: [],
        timezone: "Etc/UTC",
        mode: :timeline,
        live_mode?: true,
        live_tile: page.assigns.live_tile,
        ptz: page.assigns.ptz
      )
      |> LazyHTML.from_fragment()

    pad = "[data-fullscreen-stage] > [data-role=camera-ptz-pad]"
    assert html |> LazyHTML.query(pad) |> LazyHTML.attribute("phx-hook") == ["CameraPtzPad"]
  end

  defp open(scope, camera_id, mode, transport_pid \\ self()) do
    socket =
      assign(
        %Socket{
          endpoint: ServiceRadarWebNGWeb.Endpoint,
          transport_pid: transport_pid,
          private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}},
          assigns: %{__changed__: %{}, flash: %{}}
        },
        current_scope: scope,
        recordings_deps: recordings_deps(),
        recording_refresh_interval_ms: 0,
        ptz_deps: %{
          session: CameraPtzSessionStub,
          can_move?: fn _scope, _camera_id -> {:ok, true} end,
          find_agent: fn _agent_id -> {:ok, self()} end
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

  defp refresh(page, token) do
    page = assign(page, recording_refresh_token: token)
    {:noreply, page} = Recordings.handle_info({:refresh_timeline_tick, token}, page)
    page
  end

  defp flush_coverage do
    receive do
      {:coverage, _id} -> flush_coverage()
    after
      0 -> :ok
    end
  end

  defp recordings_deps do
    test = self()

    %{
      authorize_timeline_view: fn socket ->
        {:ok, socket.assigns.current_scope, source(socket.assigns.camera_source_id)}
      end,
      has_timeline_data?: fn _id, _scope -> true end,
      coverage: fn id, params, _scope ->
        # The page's own reads run in the page's process, its background load does not.
        if self() == test, do: send(test, {:coverage, id})
        {:ok, coverage(id, params)}
      end,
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
      display_name: "Synthetic Gate Camera",
      assigned_agent_id: "agent-example",
      discovery_assignment_id: "assignment-example",
      ptz_capabilities: %{"pan_tilt" => true, "zoom" => true, "presets" => true},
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
