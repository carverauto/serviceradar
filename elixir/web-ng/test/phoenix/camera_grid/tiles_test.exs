defmodule ServiceRadarWebNGWeb.CameraGrid.TilesTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.CameraGrid.Tiles
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRetry

  @moduletag :db_free

  test "an answer for a tile that was released, or left with its page, is ignored" do
    {[_tile], tiles, batch} = open([tile("a")])
    released = Tiles.release_hidden(tiles, MapSet.new())

    assert Tiles.opened(released, batch, answer("a")) == released
    assert Tiles.opened([tile("b")], batch, answer("a")) == [tile("b")]
  end

  test "reading the same page again keeps live and opening tiles, and gives failed and ended ones another try" do
    {_needed, tiles, batch} = open(Enum.map(~w(live opening failed ended), &tile/1))

    tiles =
      tiles
      |> Tiles.opened(batch, answer("live"))
      |> Tiles.opened(batch, refusal("failed", "Assigned agent is offline"))
      |> Tiles.opened(batch, answer("ended", :closed))

    read_again = ~w(ended live opening failed new) |> Enum.map(&tile/1) |> then(&Tiles.show(tiles, &1))

    assert Tiles.camera_ids(read_again) == ~w(ended live opening failed new)
    assert Tiles.session_ids(read_again) == MapSet.new(["session-live"])
    # The reason stays readable until the new attempt has an answer.
    assert %{error: "Assigned agent is offline"} = find(read_again, "failed")

    {needed, _tiles, _batch} = open(read_again)
    assert Tiles.camera_ids(needed) == ~w(ended failed new)
  end

  test "a live tile takes the name and the kind of its camera from the page read again" do
    {_needed, tiles, batch} = open([tile("a")])
    live = Tiles.opened(tiles, batch, answer("a"))

    assert [%{label: "Yard", sensor_kind: :radar, session: %{id: "session-a"}}] =
             Tiles.show(live, [Map.merge(tile("a"), %{label: "Yard", sensor_kind: :radar})])
  end

  test "reading the same page again does not ask a camera that refused its credentials again" do
    {_needed, tiles, batch} = open([tile("refused")])

    refused = %{id: "session-refused", status: :failed, failure_reason: "authentication_failed: 401"}
    tiles = Tiles.opened(tiles, batch, %{tile("refused") | session: refused})

    assert {[], read_again, _batch} = tiles |> Tiles.show([tile("refused")]) |> open()
    assert %{session: ^refused} = find(read_again, "refused")

    # Bringing it back into view is somebody asking.
    assert {[_tile], _tiles, _batch} = read_again |> Tiles.release_hidden(MapSet.new()) |> open()
  end

  test "a tile retrying a passing failure keeps its attempts when its page is read again, and gives them up out of view" do
    {_needed, tiles, batch} = open([tile("away"), tile("ended")])
    retry = CameraRelayRetry.refused(0)
    ended = %{id: "session-ended", status: :closed, close_reason: "relay lease expired"}

    tiles =
      tiles
      |> Tiles.opened(batch, Map.put(refusal("away", "Assigned agent is offline"), :relay_retry, retry))
      |> Tiles.opened(batch, %{tile("ended") | session: ended})

    read_again = Tiles.show(tiles, [tile("away"), tile("ended")])

    assert %{relay_retry: ^retry, error: "Assigned agent is offline"} = find(read_again, "away")
    assert %{session: ^ended} = find(read_again, "ended")
    # Their next attempt is CameraRelayRecovery's, not a fresh open of the grid.
    assert {[], _tiles, _batch} = open(read_again)
    assert CameraMultiview.waiting_for_relay?(find(read_again, "away"))

    hidden = Tiles.release_hidden(read_again, MapSet.new())
    refute Enum.any?(hidden, &(CameraMultiview.waiting_for_relay?(&1) or Map.has_key?(&1, :relay_retry)))
    assert Tiles.session_ids(hidden) == MapSet.new()

    # Refresh on the panel is somebody asking.
    {needed, _tiles, _batch} = read_again |> Tiles.retry_now(fn _tile -> false end) |> open()
    assert Tiles.camera_ids(needed) == ~w(away ended)

    # Not while CameraRelayRecovery is already asking for one of them.
    {needed, _tiles, _batch} = read_again |> Tiles.retry_now(&(&1.camera_source_id == "away")) |> open()
    assert Tiles.camera_ids(needed) == ~w(ended)
  end

  test "a tile that recovered once is retrying only while its relay is down for a passing reason" do
    recovered = fn id, session ->
      Map.merge(tile(id), %{session: session, relay_retry: CameraRelayRetry.refused(0)})
    end

    live = recovered.("live", %{id: "session-live", status: :active})
    rejected = %{id: "session-refused", status: :failed, failure_reason: "authentication_failed: 401"}
    refused = recovered.("refused", rejected)
    stopped = recovered.("stopped", %{id: "session-stopped", status: :closed, close_reason: "viewer disconnected"})

    # Refresh on the panel leaves a playing tile, and one whose camera refused its credentials, as they are.
    assert Tiles.retry_now([live, refused], fn _tile -> false end) == [live, refused]

    # A relay somebody closed is not kept across a page read: the tile is opened afresh.
    assert %{session: nil} = [stopped] |> Tiles.show([tile("stopped")]) |> find("stopped")
  end

  test "only an open says the relay is opening; a failed tile keeps its reason out of view until its retry starts" do
    assert [%{error: nil}] = Tiles.release_hidden([tile("idle")], MapSet.new())

    {_needed, tiles, batch} = open([tile("live"), tile("failed")])
    assert Enum.all?(tiles, &(&1.error == "Opening camera relay"))

    tiles =
      tiles |> Tiles.opened(batch, answer("live")) |> Tiles.opened(batch, refusal("failed", "Assigned agent is offline"))

    hidden = tiles |> Tiles.release_hidden(MapSet.new()) |> Tiles.release_hidden(MapSet.new())

    assert %{error: nil, session: nil} = find(hidden, "live")
    assert %{error: "Assigned agent is offline"} = find(hidden, "failed")
    read_again = Tiles.show(hidden, [tile("live"), tile("failed")])
    assert %{error: nil} = find(read_again, "live")
    assert %{error: "Assigned agent is offline"} = find(read_again, "failed")

    {needed, back, _batch} = open(hidden)
    assert Tiles.camera_ids(needed) == ~w(live failed)
    assert %{error: "Opening camera relay"} = find(back, "failed")
  end

  test "a tile without a relay is never opened and keeps its reason" do
    offline = %{camera_source_id: "offline", label: "Camera", session: nil, error: "Camera is offline"}

    assert {[], [^offline], _batch} = open([offline])
    assert Tiles.release_hidden([offline], MapSet.new()) == [offline]
  end

  test "a session that can no longer be read takes its camera off the page; one that timed out does not reopen itself" do
    {_needed, tiles, batch} = open([tile("a"), tile("b")])
    tiles = tiles |> Tiles.opened(batch, answer("a")) |> Tiles.opened(batch, answer("b"))

    assert tiles |> Tiles.refresh("session-a", fn _tile -> nil end) |> Tiles.camera_ids() == ["b"]

    unread = Tiles.refresh(tiles, "session-a", &%{&1 | error: "The database did not answer"})
    assert %{error: nil} = unread |> Tiles.release_hidden(MapSet.new()) |> find("a")

    timed_out = Tiles.refresh(tiles, "session-a", &%{&1 | session: nil, error: "Relay opening timed out"})
    assert {[], _tiles, _batch} = open(timed_out)
  end

  defp open(tiles) do
    batch = make_ref()
    {needed, tiles} = Tiles.start_opening(tiles, tiles |> Tiles.camera_ids() |> MapSet.new(), batch)
    {needed, tiles, batch}
  end

  defp tile(id),
    do: %{camera_source_id: id, stream_profile_id: "profile-#{id}", label: id, detail: "", session: nil, error: nil}

  defp answer(id, status \\ :active), do: %{tile(id) | session: %{id: "session-#{id}", status: status}}
  defp refusal(id, reason), do: %{tile(id) | error: reason}
  defp find(tiles, id), do: Enum.find(tiles, &(&1.camera_source_id == id))
end
