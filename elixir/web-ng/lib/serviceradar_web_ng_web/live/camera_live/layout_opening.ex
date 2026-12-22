defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpening do
  @moduledoc """
  Shows each viewport of a multiview layout as soon as its relay opens,
  instead of when the whole layout has.

  `CameraMultiview.open_preview_tiles/3` reports every opened viewport through
  the callback built here, tagged with the request it belongs to, so a viewport
  of a superseded layout request is recognised and ignored.

  A slot is a viewport's identity: a viewport stays in its slot from the moment
  it is shown, and removing a camera empties its slot instead of moving the
  others. A camera is on the page at most once (`put_tile/3`). Each relay session has at most one fallback refresh timer, whichever
  layout request or refresh scheduled it.
  """

  alias ServiceRadarWebNGWeb.CameraMultiview

  @doc "A new request id and the callback that reports its viewports to `live_view`."
  def start(live_view) do
    request = make_ref()
    {request, fn {slot, tile} -> send(live_view, {:camera_layout_tile, request, slot, tile}) end}
  end

  @doc """
  The viewports a new layout of `count` slots starts from: each viewport that
  shows a session stays in its slot when the slot still exists, and otherwise
  moves to the first free one; the rest are opening.
  """
  def keep(tiles, count) do
    opening = Enum.map(0..(count - 1)//1, &opening_tile/1)

    {in_range, beyond} =
      tiles
      |> Enum.with_index()
      |> Enum.filter(fn {tile, _slot} -> tile.session end)
      |> Enum.split_with(fn {_tile, slot} -> slot < count end)

    kept = Enum.reduce(in_range, opening, fn {tile, slot}, kept -> put_tile(kept, slot, tile) end)

    Enum.reduce(beyond, kept, fn {tile, _slot}, kept ->
      case Enum.find_index(kept, &is_nil(&1.session)) do
        nil -> kept
        free -> put_tile(kept, free, tile)
      end
    end)
  end

  @doc "Puts an opened viewport in its slot, or `:ignore` when the slot is gone or its camera was removed."
  def place(tiles, removed_camera_ids, slot, tile) do
    if slot >= length(tiles) or removed?(tile, removed_camera_ids),
      do: :ignore,
      else: {:ok, put_tile(tiles, slot, tile)}
  end

  @doc """
  The finished layout, slot by slot: a removed camera's slot is empty, and a
  camera already on the page keeps its tile (and so its player), including a
  session refreshed since it was shown.
  """
  def reconcile(tiles, current, removed_camera_ids) do
    slots = length(tiles)
    current = Enum.take(current, slots) ++ Enum.map(length(current)..(slots - 1)//1, &empty_tile/1)

    tiles
    |> Enum.with_index()
    |> Enum.reduce(current, fn {tile, slot}, acc -> put_tile(acc, slot, tile) end)
    |> empty_removed(removed_camera_ids)
  end

  @doc """
  Puts `tile` in `slot`, keeping every camera on the page at most once. A
  camera already showing a session keeps that tile, so its player is not
  remounted; when that is in another slot, the incoming slot is left empty for
  the next camera unless it shows another camera.
  """
  def put_tile(tiles, slot, tile) do
    case shown_slot(tiles, tile) do
      ^slot ->
        tiles

      nil ->
        List.replace_at(tiles, slot, tile)

      _elsewhere ->
        if Enum.at(tiles, slot).session, do: tiles, else: List.replace_at(tiles, slot, empty_tile(slot))
    end
  end

  @doc "Empties the slots of removed cameras and leaves every other viewport where it is."
  def empty_removed(tiles, removed_camera_ids) do
    tiles
    |> Enum.with_index()
    |> Enum.map(fn {tile, slot} -> if removed?(tile, removed_camera_ids), do: empty_tile(slot), else: tile end)
  end

  def opening_tile(slot) do
    %{label: "Camera #{slot + 1}", detail: "Opening relay session", session: nil, error: "Opening camera relay"}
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

  defp shown_slot(tiles, tile) do
    case Map.get(tile, :camera_source_id) do
      source_id when is_binary(source_id) ->
        Enum.find_index(tiles, &(&1.session != nil and Map.get(&1, :camera_source_id) == source_id))

      _none ->
        nil
    end
  end

  defp removed?(tile, removed_camera_ids), do: MapSet.member?(removed_camera_ids, Map.get(tile, :camera_source_id))
end
