defmodule ServiceRadarWebNGWeb.CameraGrid.Tiles do
  @moduledoc """
  The tiles of the camera grid page being shown, as a plain list.

  Every tile names its camera and shows its still. Only a tile the browser
  reports as visible is opened, and one that leaves the view gives up its relay
  session: its player leaves the page, which ends the viewer. While a tile's
  relay is being opened, `:opening` holds the reference of the batch it was
  requested in, so an answer that arrives after the tile was released, or after
  the page changed, is ignored.

  A tile whose relay failed or was refused keeps its camera, its still and the
  reason. The reason stays until the next open starts. It is tried again when
  it comes back into view or when its page is read again; a camera that refused
  its credentials, or whose setup cannot work, only when it comes back into view.
  A tile whose relay ended or was refused for a passing reason keeps its ended
  session and its count of attempts (`:relay_retry`) when its page is read
  again: `CameraRelayRecovery` asks again, spaced and limited. A tile out of view
  gives up its attempts.
  """

  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRetry

  @opening "Opening camera relay"

  @type tile :: map()

  @doc """
  The tiles of a newly read page. A camera already on the page keeps its live or
  opening session, so reading the same page again does not restart its video.
  """
  @spec show([tile()], [tile()]) :: [tile()]
  def show(shown, tiles) do
    shown = Map.new(shown, &{&1.camera_source_id, &1})

    Enum.map(tiles, fn tile ->
      before = Map.get(shown, tile.camera_source_id)

      cond do
        before && streamable?(tile) && keep?(before) ->
          Map.merge(before, Map.take(tile, [:label, :detail, :sensor_kind]))

        before && streamable?(before) && streamable?(tile) ->
          %{idle(tile) | error: before.error}

        true ->
          idle(tile)
      end
    end)
  end

  @doc """
  Gives up the wait of every tile retrying its relay, so that it is opened again
  now, except a tile `opening?` says a relay is already being asked for.
  """
  @spec retry_now([tile()], (tile() -> boolean())) :: [tile()]
  def retry_now(tiles, opening?), do: Enum.map(tiles, &if(retrying?(&1) and not opening?.(&1), do: idle(&1), else: &1))

  @doc "Releases every tile whose camera is not in `visible`."
  @spec release_hidden([tile()], MapSet.t(String.t())) :: [tile()]
  def release_hidden(tiles, visible) do
    Enum.map(tiles, fn tile ->
      if streamable?(tile) and not MapSet.member?(visible, tile.camera_source_id), do: idle(tile), else: tile
    end)
  end

  @doc """
  Marks the visible tiles that need a relay as opening in `batch`, and returns
  them with the updated list.
  """
  @spec start_opening([tile()], MapSet.t(String.t()), reference()) :: {[tile()], [tile()]}
  def start_opening(tiles, visible, batch) do
    needed =
      for tile <- tiles,
          MapSet.member?(visible, tile.camera_source_id),
          streamable?(tile) and is_nil(tile.session) and is_nil(tile[:opening]) and not failed?(tile),
          do: tile

    ids = MapSet.new(needed, & &1.camera_source_id)
    {needed, update_where(tiles, &(&1.camera_source_id in ids), &Map.merge(&1, %{opening: batch, error: @opening}))}
  end

  @doc "Shows the answer to an open requested in `batch`, when the tile still waits for it."
  @spec opened([tile()], reference(), tile()) :: [tile()]
  def opened(tiles, batch, answer) do
    update_where(
      tiles,
      &(&1.camera_source_id == answer.camera_source_id and &1[:opening] == batch),
      &(&1 |> Map.merge(answer) |> Map.merge(%{opening: nil, failed: is_nil(answer.session)}))
    )
  end

  @doc "Fails the tiles still waiting for `batch`, whose opener stopped."
  @spec batch_failed([tile()], reference()) :: [tile()]
  def batch_failed(tiles, batch) do
    update_where(
      tiles,
      &(&1[:opening] == batch),
      &Map.merge(&1, %{opening: nil, failed: true, error: "Camera relay could not be opened"})
    )
  end

  @doc """
  Passes the tile showing `session_id` through `refresh`; a `nil` result takes
  its camera off the page.
  """
  @spec refresh([tile()], String.t(), (tile() -> tile() | nil)) :: [tile()]
  def refresh(tiles, session_id, refresh) do
    Enum.flat_map(tiles, fn tile ->
      if CameraMultiview.session_id(tile) == session_id,
        do: for(tile <- List.wrap(refresh.(tile)), do: Map.put(tile, :failed, is_nil(tile.session))),
        else: [tile]
    end)
  end

  @spec camera_ids([tile()]) :: [String.t()]
  def camera_ids(tiles), do: Enum.map(tiles, & &1.camera_source_id)

  @doc "The relay sessions the tiles show."
  @spec session_ids([tile()]) :: MapSet.t(String.t())
  def session_ids(tiles), do: for(tile <- tiles, id = CameraMultiview.session_id(tile), into: MapSet.new(), do: id)

  defp keep?(%{session: session} = tile),
    do:
      tile[:opening] || CameraMultiview.live_session?(session) || CameraRelayRetry.final_failure?(session) ||
        retrying?(tile)

  defp retrying?(tile) do
    case Map.get(tile, :session) do
      nil -> is_struct(tile[:relay_retry], CameraRelayRetry)
      session -> CameraRelayRetry.retryable?(session)
    end
  end

  defp idle(tile) do
    if streamable?(tile) do
      # Only a tile without a session or an open under way has a failure to explain.
      error = if tile[:opening] || tile.session, do: nil, else: tile.error
      tile |> Map.merge(%{session: nil, opening: nil, failed: false, error: error}) |> Map.delete(:relay_retry)
    else
      tile
    end
  end

  defp streamable?(tile), do: is_binary(Map.get(tile, :stream_profile_id))
  defp failed?(tile), do: Map.get(tile, :failed, false)

  defp update_where(tiles, match?, update), do: Enum.map(tiles, &if(match?.(&1), do: update.(&1), else: &1))
end
