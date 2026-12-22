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
    tile = %{label: "Camera", session: %RelaySession{id: relay_id, status: :opening}}
    other = %{label: "Other camera", session: %RelaySession{id: Ecto.UUID.generate(), status: :opening}}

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
    socket = socket(%{camera_tiles: [tile, other]})

    assert {:noreply, socket} =
             CameraIndex.handle_info({:camera_relay_state, %{relay_session_id: relay_id}}, socket)

    assert_received {:relay_session_fetched, ^relay_id}
    refute_received {:relay_session_fetched, _}
    assert [%{session: %RelaySession{status: :active}}, ^other] = socket.assigns.camera_tiles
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

  describe "a layout that is still opening" do
    setup do
      previous = Application.get_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms)
      Application.put_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms, 10)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms, previous),
          else: Application.delete_env(:serviceradar_web_ng, :camera_relay_poll_interval_ms)
      end)

      request = make_ref()
      placeholder = %{label: "Camera 1", detail: "Opening relay session", session: nil, error: "Opening camera relay"}

      socket =
        socket(%{
          camera_tiles: [placeholder, %{placeholder | label: "Camera 2"}],
          camera_layout_request: request,
          camera_layout_shown: MapSet.new(),
          camera_layout_open_in_flight?: true,
          camera_layout_opening_key: {2, "auto"},
          pending_layout_request: nil,
          removed_camera_ids: MapSet.new(),
          relay_notice: nil
        })

      %{request: request, socket: socket}
    end

    test "shows a viewport as soon as it opens, and ignores one from an outdated request",
         %{request: request, socket: socket, tile: tile} do
      tile = Map.put(tile, :camera_source_id, "front-camera")

      assert {:noreply, ^socket} = CameraIndex.handle_info({:camera_layout_tile, make_ref(), 1, tile}, socket)

      assert {:noreply, shown} = CameraIndex.handle_info({:camera_layout_tile, request, 1, tile}, socket)
      assert [%{session: nil}, ^tile] = shown.assigns.camera_tiles
      assert MapSet.member?(shown.assigns.camera_relay_subscriptions, tile.session.id)
    end

    test "ignores a viewport of a camera removed while the layout opened",
         %{request: request, socket: socket, tile: tile} do
      tile = Map.put(tile, :camera_source_id, "removed-camera")
      socket = put_in(socket.assigns.removed_camera_ids, MapSet.new(["removed-camera"]))

      assert {:noreply, ^socket} = CameraIndex.handle_info({:camera_layout_tile, request, 0, tile}, socket)
    end

    test "the finished layout keeps the viewport already shown, with one refresh timer per tile",
         %{request: request, socket: socket, tile: tile, other: other} do
      shown_id = tile.session.id
      other_id = other.session.id

      {:noreply, socket} = CameraIndex.handle_info({:camera_layout_tile, request, 0, tile}, socket)
      assert_receive {:refresh_camera_multiview_relay_session, ^shown_id}

      # A relay state broadcast refreshed the shown tile before the layout finished.
      refreshed = put_in(tile.session.status, :active)
      socket = put_in(socket.assigns.camera_tiles, List.replace_at(socket.assigns.camera_tiles, 0, refreshed))

      assert {:noreply, finished} =
               CameraIndex.handle_async(:camera_layout_open, {:ok, {2, "auto", [tile, other]}}, socket)

      assert [^refreshed, ^other] = finished.assigns.camera_tiles
      assert_receive {:refresh_camera_multiview_relay_session, ^other_id}
      refute_receive {:refresh_camera_multiview_relay_session, ^shown_id}, 50
      assert finished.assigns.camera_layout_request == nil
    end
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
          %{__changed__: %{}, current_scope: nil, camera_relay_subscriptions: MapSet.new()},
          assigns
        )
    }
  end
end
