defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpening do
  @moduledoc """
  Shows each viewport of a multiview layout as soon as its relay opens,
  instead of when the whole layout has.

  `CameraMultiview.open_preview_tiles/3` reports every opened viewport through
  the callback built here, tagged with the request it belongs to, so a viewport
  of a superseded layout request is recognised and ignored.

  A slot is a viewport's identity: a viewport stays in its slot from the moment
  it is shown, and removing a camera empties its slot instead of moving the
  others. The slot an opener reports is only a preferred position (`place/3`),
  so a camera is on the page at most once and keeps the slot it is shown in.
  Each relay session has at most one fallback refresh timer, whichever layout
  request or refresh scheduled it.
  """

  alias ServiceRadarWebNGWeb.CameraMultiview

  @doc """
  A new request id, the callback that reports its viewports to `live_view`, and
  the one that reports the camera ids it loaded.
  """
  def start(live_view) do
    request = make_ref()

    {request, fn {slot, tile} -> send(live_view, {:camera_layout_tile, request, slot, tile}) end,
     fn ids -> send(live_view, {:camera_layout_candidates, request, ids}) end}
  end

  @doc """
  The viewports a new layout of `count` slots starts from: each viewport that
  shows a live session stays in its slot when the slot still exists, and
  otherwise moves to the first free one; the rest are opening.
  """
  def keep(tiles, count) do
    opening = Enum.map(0..(count - 1)//1, &opening_tile/1)
    shown = tiles |> Enum.with_index() |> Enum.filter(fn {tile, _slot} -> live?(tile) end)
    {in_range, beyond} = Enum.split_with(shown, fn {_tile, slot} -> slot < count end)

    kept = Enum.reduce(in_range, opening, fn {tile, slot}, kept -> List.replace_at(kept, slot, tile) end)
    Enum.reduce(beyond, kept, fn {tile, slot}, kept -> place(kept, slot, tile) end)
  end

  @doc """
  Shows an opened viewport. `preferred_slot` is only where it would like to be:
  a camera already on the page with the same session, or live with the same
  stream profile, is left as it is, so its player is not remounted and a
  refreshed session or a later close stays; any other
  tile of that camera is replaced where it is; a camera not on the page takes
  the preferred slot when that is free, else the first free slot, else nothing
  changes.
  """
  def place(tiles, preferred_slot, tile) do
    replace_camera(tiles, preferred_slot, tile, fn shown ->
      CameraMultiview.session_id(shown) == CameraMultiview.session_id(tile) or
        (live?(shown) and same_profile?(shown, tile))
    end)
  end

  @doc """
  The finished layout from the opened `results`, in slot order: a slot whose
  camera is not among the results or was removed is emptied, every opened
  camera is placed once, and a failure replaces its camera's tile unless that
  is live, or fills a free slot.
  """
  def finish(tiles, results, removed_camera_ids) do
    results = results |> Enum.with_index() |> Enum.reject(fn {tile, _slot} -> removed?(tile, removed_camera_ids) end)
    {opened, failed} = Enum.split_with(results, fn {tile, _slot} -> tile.session end)

    tiles =
      tiles
      |> Enum.with_index()
      |> Enum.map(fn {tile, slot} ->
        if Enum.any?(results, fn {result, _slot} -> same_camera?(tile, result) end), do: tile, else: empty_tile(slot)
      end)

    tiles = Enum.reduce(opened, tiles, fn {tile, slot}, tiles -> place(tiles, slot, tile) end)

    Enum.reduce(failed, tiles, fn {tile, slot}, tiles -> replace_camera(tiles, slot, tile, &live?/1) end)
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

  @doc "Whether a tile shows a relay session that can still deliver media."
  def live?(tile), do: CameraMultiview.live_session?(tile.session)

  defp replace_camera(tiles, preferred_slot, tile, keep_shown?) do
    case Enum.find_index(tiles, &same_camera?(&1, tile)) do
      nil -> put_free(tiles, preferred_slot, tile)
      slot -> if keep_shown?.(Enum.at(tiles, slot)), do: tiles, else: List.replace_at(tiles, slot, tile)
    end
  end

  defp put_free(tiles, preferred_slot, tile) do
    slot = if free?(Enum.at(tiles, preferred_slot)), do: preferred_slot, else: Enum.find_index(tiles, &free?/1)
    if slot, do: List.replace_at(tiles, slot, tile), else: tiles
  end

  defp free?(%{session: nil} = tile), do: not is_binary(Map.get(tile, :camera_source_id))
  defp free?(_tile), do: false

  defp same_camera?(shown, tile) do
    source_id = Map.get(tile, :camera_source_id)
    is_binary(source_id) and Map.get(shown, :camera_source_id) == source_id
  end

  defp same_profile?(shown, tile), do: Map.get(shown, :stream_profile_id) == Map.get(tile, :stream_profile_id)

  defp removed?(tile, removed_camera_ids), do: MapSet.member?(removed_camera_ids, Map.get(tile, :camera_source_id))
end
