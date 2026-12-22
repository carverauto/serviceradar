defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpening do
  @moduledoc """
  Shows each viewport of a multiview layout as soon as its relay opens,
  instead of when the whole layout has.

  `CameraMultiview.open_preview_tiles/3` reports every opened viewport through
  the callback built here, tagged with the request it belongs to, so a viewport
  of a superseded layout request is recognised and ignored.

  A slot is a viewport's identity: a viewport stays in its slot from the moment
  it is shown, and removing a camera empties its slot instead of moving the
  others. Each relay session has at most one fallback refresh timer, whichever
  layout request or refresh scheduled it.
  """

  alias ServiceRadarWebNGWeb.CameraMultiview

  @doc "A new request id and the callback that reports its viewports to `live_view`."
  def start(live_view) do
    request = make_ref()
    {request, fn {slot, tile} -> send(live_view, {:camera_layout_tile, request, slot, tile}) end}
  end

  @doc "Puts an opened viewport in its slot, or `:ignore` when the slot is gone or its camera was removed."
  def place(tiles, removed_camera_ids, slot, tile) do
    if slot >= length(tiles) or removed?(tile, removed_camera_ids),
      do: :ignore,
      else: {:ok, List.replace_at(tiles, slot, tile)}
  end

  @doc """
  The finished layout, slot by slot: a removed camera's slot is empty, and a
  slot already showing the same camera keeps its tile (and so its player),
  including a session refreshed since it was shown.
  """
  def reconcile(tiles, current, removed_camera_ids) do
    tiles
    |> Enum.with_index()
    |> Enum.map(fn {tile, slot} ->
      shown = Enum.at(current, slot)

      cond do
        removed?(tile, removed_camera_ids) -> empty_tile(slot)
        showing_same_camera?(shown, tile) -> shown
        true -> tile
      end
    end)
  end

  @doc "Empties the slots of removed cameras and leaves every other viewport where it is."
  def empty_removed(tiles, removed_camera_ids) do
    tiles
    |> Enum.with_index()
    |> Enum.map(fn {tile, slot} -> if removed?(tile, removed_camera_ids), do: empty_tile(slot), else: tile end)
  end

  def empty_tile(slot) do
    %{label: "Camera #{slot + 1}", detail: "Unassigned viewport", session: nil, error: "No relay-capable camera selected"}
  end

  @doc "Arms a fallback refresh for each tile's session that has none outstanding."
  def schedule_refreshes(timers, tiles) do
    Enum.reduce(tiles, timers, fn tile, timers ->
      case CameraMultiview.session_id(tile) do
        session_id when is_binary(session_id) and not is_map_key(timers, session_id) ->
          message = {:refresh_camera_multiview_relay_session, session_id}
          Map.put(timers, session_id, Process.send_after(self(), message, CameraMultiview.fallback_refresh_ms()))

        _ ->
          timers
      end
    end)
  end

  @doc "Forgets a session's refresh timer once it has fired."
  def refresh_fired(timers, session_id), do: Map.delete(timers, session_id)

  defp showing_same_camera?(%{session: %{}} = shown, tile) do
    source_id = Map.get(tile, :camera_source_id)
    is_binary(source_id) and Map.get(shown, :camera_source_id) == source_id
  end

  defp showing_same_camera?(_shown, _tile), do: false

  defp removed?(tile, removed_camera_ids), do: MapSet.member?(removed_camera_ids, Map.get(tile, :camera_source_id))
end
