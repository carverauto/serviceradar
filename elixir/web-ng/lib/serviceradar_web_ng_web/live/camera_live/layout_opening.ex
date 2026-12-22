defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpening do
  @moduledoc """
  Shows each viewport of a multiview layout as soon as its relay opens,
  instead of when the whole layout has.

  `CameraMultiview.open_preview_tiles/3` reports every opened viewport through
  the callback built here, tagged with the request it belongs to, so a viewport
  of an outdated layout request is recognised and ignored.
  """

  alias ServiceRadarWebNGWeb.CameraMultiview

  @doc "A new request id and the callback that reports its viewports to `live_view`."
  def start(live_view) do
    request = make_ref()
    {request, fn {slot, tile} -> send(live_view, {:camera_layout_tile, request, slot, tile}) end}
  end

  @doc "Puts an opened viewport in its slot, or `:ignore` when the slot is gone or its camera was removed."
  def place(tiles, removed_camera_ids, slot, tile) do
    if slot >= length(tiles) or MapSet.member?(removed_camera_ids, Map.get(tile, :camera_source_id)),
      do: :ignore,
      else: {:ok, List.replace_at(tiles, slot, tile)}
  end

  @doc "The final tiles, keeping the tile (and so the player) of every session already on the page."
  def keep_shown(tiles, current) do
    current = current |> Map.new(&{CameraMultiview.session_id(&1), &1}) |> Map.delete(nil)
    Enum.map(tiles, &Map.get(current, CameraMultiview.session_id(&1), &1))
  end
end
