defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpening do
  @moduledoc """
  Shows each viewport of a multiview layout as soon as its relay opens,
  instead of when the whole layout has. Until then the viewport names the camera
  being opened, so its latest still can be shown (`show_candidates/3`).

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
  A new request id and the `CameraMultiview.open_preview_tiles/3` options that
  report to `live_view` its viewports, the candidates it loaded in the order they
  are tried, and each spare opened for a slot whose camera failed.
  """
  def start(live_view) do
    request = make_ref()

    {request,
     on_tile: fn {slot, tile} -> send(live_view, {:camera_layout_tile, request, slot, tile}) end,
     on_candidates: fn candidates -> send(live_view, {:camera_layout_candidates, request, candidates}) end,
     on_spare: fn {slot, candidate} -> send(live_view, {:camera_layout_spare, request, slot, candidate}) end}
  end

  @doc """
  Names the camera each slot is opening. `candidates` are the cameras being
  opened, in slot order. A camera already on the page stays as it is, a removed
  one is left out, and the others take their own slot when it is free and
  otherwise the first free one. A camera with no slot left is shown once its
  relay opens and the layout finishes.
  """
  def show_candidates(tiles, candidates, removed_camera_ids) do
    {own_slot, moved} =
      candidates
      |> Enum.with_index()
      |> Enum.reject(fn {candidate, _slot} ->
        removed?(candidate, removed_camera_ids) or Enum.any?(tiles, &same_camera?(&1, candidate))
      end)
      |> Enum.split_with(fn {_candidate, slot} -> free?(Enum.at(tiles, slot)) end)

    Enum.reduce(own_slot ++ moved, tiles, fn {candidate, slot}, tiles ->
      put_free(tiles, slot, opening_camera_tile(candidate, slot))
    end)
  end

  @doc """
  Names the spare opened for `slot` in the viewport that named the camera which
  failed there, else in a free one. A live viewport is never replaced, and a
  spare already on the page or removed is not named again: the failed camera's
  viewport is then only opening.
  """
  def show_spare(tiles, slot, spare, removed_camera_ids) do
    tile =
      if not removed?(spare, removed_camera_ids) and not Enum.any?(tiles, &same_camera?(&1, spare)),
        do: opening_camera_tile(spare, slot)

    case Enum.find_index(tiles, &(Map.get(&1, :opening_slot) == slot)) do
      nil when is_nil(tile) -> tiles
      nil -> put_free(tiles, slot, tile)
      at -> List.replace_at(tiles, at, tile || opening_tile(at))
    end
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
  tile of that camera is replaced where it is. A camera not on the page is the
  replacement for the one that failed to open for `preferred_slot`, so it takes
  the viewport still naming that one, else the preferred slot when that is free,
  else the first free slot, else nothing changes.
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

  # `opening_slot` is the opener's slot, which is not always where the tile is.
  defp opening_camera_tile(candidate, slot) do
    Map.merge(candidate, %{
      session: nil,
      error: Map.get(candidate, :error) || "Opening camera relay",
      opening_slot: slot
    })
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
      nil -> put_new(tiles, preferred_slot, tile)
      slot -> if keep_shown?.(Enum.at(tiles, slot)), do: tiles, else: List.replace_at(tiles, slot, tile)
    end
  end

  defp put_new(tiles, preferred_slot, tile) do
    case Enum.find_index(tiles, &(Map.get(&1, :opening_slot) == preferred_slot)) do
      nil -> put_free(tiles, preferred_slot, tile)
      slot -> List.replace_at(tiles, slot, tile)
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
