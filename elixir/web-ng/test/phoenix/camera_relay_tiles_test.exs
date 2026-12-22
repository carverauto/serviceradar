defmodule ServiceRadarWebNGWeb.CameraRelayTilesTest do
  use ExUnit.Case, async: false

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadarWebNGWeb.CameraLive.Index, as: CameraIndex
  alias ServiceRadarWebNGWeb.CameraLive.Show, as: CameraShow
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.DashboardLive.Index, as: DashboardIndex

  @moduletag :db_free

  setup_all do
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

    if !Process.whereis(ServiceRadar.PubSub) do
      start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    end

    :ok
  end

  setup do
    previous_fetcher = Application.get_env(:serviceradar_web_ng, :camera_relay_session_fetcher)
    test_pid = self()

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn id, _opts ->
      send(test_pid, {:relay_session_fetched, id})
      {:ok, %RelaySession{id: id, status: :active, media_ingest_id: "core-media-tile"}}
    end)

    on_exit(fn ->
      if previous_fetcher do
        Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, previous_fetcher)
      else
        Application.delete_env(:serviceradar_web_ng, :camera_relay_session_fetcher)
      end
    end)

    relay_id = Ecto.UUID.generate()

    tile = %{
      camera_source_id: Ecto.UUID.generate(),
      label: "Camera",
      session: %RelaySession{id: relay_id, status: :opening}
    }

    other = %{
      camera_source_id: Ecto.UUID.generate(),
      label: "Other camera",
      session: %RelaySession{id: Ecto.UUID.generate(), status: :opening}
    }

    %{relay_id: relay_id, tile: tile, other: other}
  end

  test "a camera tile subscribes to its relay session's state broadcasts", %{relay_id: relay_id, tile: tile} do
    subscribed = CameraMultiview.subscribe_relay_state(MapSet.new(), tile)
    assert MapSet.member?(subscribed, relay_id)
    # Subscribing again is a no-op, so a broadcast is delivered once.
    assert CameraMultiview.subscribe_relay_state(subscribed, tile) == subscribed

    :ok = RelayPubSub.broadcast_state(relay_id, %{relay_session_id: relay_id, viewer_count: 1})
    assert_receive {:camera_relay_state, %{relay_session_id: ^relay_id}}
    refute_receive {:camera_relay_state, _}, 50
  end

  test "the multiview refreshes only the broadcasting tile when relay state changes",
       %{relay_id: relay_id, tile: tile, other: other} do
    socket = socket(%{camera_tiles: [tile, other], layout_count: 2})

    assert {:noreply, socket} =
             CameraIndex.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, socket)

    assert_received {:relay_session_fetched, ^relay_id}
    refute_received {:relay_session_fetched, _}
    assert [%{session: %RelaySession{status: :active}}, ^other] = socket.assigns.camera_tiles
  end

  test "a tile whose session is no longer readable empties its slot; a failed read keeps it",
       %{relay_id: relay_id, tile: tile, other: other} do
    socket =
      socket(%{
        camera_tiles: [tile, other],
        layout_count: 2,
        removed_camera_ids: MapSet.new(),
        camera_layout_open_in_flight?: false
      })

    Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn _id, _opts ->
      {:error, :timeout}
    end)

    assert {:noreply, kept} = CameraIndex.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, socket)
    assert [%{label: "Camera", session: %RelaySession{id: ^relay_id}}, ^other] = kept.assigns.camera_tiles

    for unreadable <- [{:ok, nil}, {:error, Ash.Error.Forbidden.exception([])}] do
      Application.put_env(:serviceradar_web_ng, :camera_relay_session_fetcher, fn _id, _opts -> unreadable end)

      assert {:noreply, dropped} =
               CameraIndex.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, socket)

      assert [%{session: nil, error: "No relay-capable camera selected"} = emptied, ^other] =
               dropped.assigns.camera_tiles

      refute Map.has_key?(emptied, :camera_source_id)

      assert {:noreply, dashboard} =
               DashboardIndex.handle_info(
                 {:camera_relay_state, %{relay_session_id: relay_id}},
                 socket(%{camera_preview_tiles: [tile, other]})
               )

      assert dashboard.assigns.camera_preview_tiles == [other]

      detail_socket = socket(%{camera_tile: tile})

      assert {:noreply, detail} =
               CameraShow.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, detail_socket)

      assert detail.assigns.camera_tile == CameraMultiview.unreadable_tile()
    end
  end

  test "a layout's recording lookup updates the links of its cameras only, and a superseded one is ignored",
       %{tile: tile, other: other} do
    request = make_ref()
    kept_id = Ecto.UUID.generate()

    socket =
      socket(%{
        camera_tiles: [tile, other],
        recording_access_request: request,
        recording_camera_ids: MapSet.new([kept_id, other.camera_source_id])
      })

    ids = [tile.camera_source_id, other.camera_source_id]
    allowed = MapSet.new([tile.camera_source_id])

    assert {:noreply, updated} =
             CameraIndex.handle_async(:camera_recording_access, {:ok, {request, ids, allowed}}, socket)

    assert updated.assigns.recording_camera_ids == MapSet.new([kept_id, tile.camera_source_id])

    assert {:noreply, ^socket} =
             CameraIndex.handle_async(:camera_recording_access, {:ok, {make_ref(), ids, allowed}}, socket)

    assert {:noreply, ^socket} =
             CameraIndex.handle_async(:camera_recording_access, {:exit, :timeout}, socket)
  end

  test "dashboard previews refresh only the broadcasting tile when relay state changes",
       %{relay_id: relay_id, tile: tile, other: other} do
    socket = socket(%{camera_preview_tiles: [tile, other]})

    assert {:noreply, socket} =
             DashboardIndex.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, socket)

    assert_received {:relay_session_fetched, ^relay_id}
    refute_received {:relay_session_fetched, _}
    assert [%{session: %RelaySession{status: :active}}, ^other] = socket.assigns.camera_preview_tiles
  end

  test "the detail page refreshes its tile only for its own session's broadcast",
       %{relay_id: relay_id, tile: tile, other: other} do
    socket = socket(%{camera_tile: tile})
    other_id = other.session.id

    assert {:noreply, ^socket} =
             CameraShow.handle_info({:camera_relay_state, %{relay_session_id: other_id}}, socket)

    refute_received {:relay_session_fetched, _}

    assert {:noreply, socket} =
             CameraShow.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, socket)

    assert_received {:relay_session_fetched, ^relay_id}
    assert %{session: %RelaySession{status: :active}} = socket.assigns.camera_tile
  end

  test "the fallback refresh is a slow safety net, not a per-second poll" do
    previous = Application.get_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms)
    Application.delete_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms)

    try do
      assert CameraMultiview.fallback_refresh_ms() >= 10_000
    after
      if previous, do: Application.put_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms, previous)
    end
  end

  for index <- [DashboardIndex, CameraIndex, CameraShow],
      event <- [
        :camera_relay_webrtc_candidate,
        :camera_relay_webrtc_closed,
        :camera_relay_chunk,
        :camera_relay_viewer_chunk,
        :unexpected_relay_event
      ] do
    test "#{inspect(index)} keeps its socket on #{event}", %{relay_id: relay_id, tile: tile} do
      socket = socket(%{camera_preview_tiles: [tile], camera_tiles: [tile], camera_tile: tile})

      message =
        {unquote(event),
         %{
           relay_session_id: relay_id,
           viewer_id: Ecto.UUID.generate(),
           transport: "membrane_webrtc",
           reason: "viewer closed webrtc signaling session"
         }}

      assert unquote(index).handle_info(message, socket) == {:noreply, socket}
      refute_received {:relay_session_fetched, _}
    end
  end

  defp socket(assigns) do
    %Socket{
      assigns:
        Map.merge(
          %{__changed__: %{}, current_scope: nil, camera_relay_subscriptions: MapSet.new(), camera_refresh_timers: %{}},
          assigns
        )
    }
  end
end
