defmodule ServiceRadarWebNGWeb.CameraLive.LayoutOpeningTest do
  @moduledoc """
  Where each opened viewport lands. The expected layouts follow the placement
  rule a viewer sees: a camera is on the page at most once, a shown camera keeps
  its slot and player unless its stream profile changed, and no shown camera is
  overwritten while another slot is free.
  """

  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.CameraLive.LayoutOpening

  @moduletag :db_free

  describe "place/3" do
    test "a camera already shown with the same profile keeps its tile and refreshed session" do
      tiles = [shown("cam-a", "refreshed"), free(1)]

      assert LayoutOpening.place(tiles, 1, shown("cam-a", "older")) == tiles
    end

    test "a camera shown with another profile is replaced where it is" do
      tiles = [free(0), shown("cam-a", "medium-session", "medium")]

      assert [%{session: nil}, %{session: %{id: "low-session"}}] =
               LayoutOpening.place(tiles, 0, shown("cam-a", "low-session", "low"))
    end

    test "a camera whose shown session ended is replaced where it is" do
      tiles = [free(0), shown("cam-a", "ended", "medium", :closed)]

      assert [%{session: nil}, %{session: %{id: "reopened"}}] =
               LayoutOpening.place(tiles, 0, shown("cam-a", "reopened"))
    end

    test "the opener's copy of a session the page has since seen close leaves the closed tile" do
      tiles = [free(0), shown("cam-a", "same", "medium", :closed)]

      assert LayoutOpening.place(tiles, 0, shown("cam-a", "same")) == tiles
    end

    test "a camera a refresh left without a session is replaced where it is" do
      tiles = [free(0), failed("cam-a")]

      assert [nil, "cam-a"] = ids(LayoutOpening.place(tiles, 0, shown("cam-a", "reopened")))
    end

    test "a new camera takes its preferred slot when it shows no session" do
      assert ["cam-b", nil] = ids(LayoutOpening.place([free(0), free(1)], 0, shown("cam-b", "s")))
    end

    test "a new camera never overwrites a shown one while another slot is free" do
      tiles = [shown("cam-a", "a"), free(1)]

      assert ["cam-a", "cam-b"] = ids(LayoutOpening.place(tiles, 0, shown("cam-b", "b")))
    end

    test "a new camera with no free slot changes nothing" do
      tiles = [shown("cam-a", "a")]

      assert LayoutOpening.place(tiles, 0, shown("cam-b", "b")) == tiles
    end
  end

  describe "finish/3" do
    test "empties cameras not among the results and removed ones, then fills failures into free slots" do
      tiles = [shown("cam-gone", "g"), shown("cam-removed", "r"), shown("cam-kept", "k"), free(3)]
      results = [failed("cam-failed"), shown("cam-removed", "r"), shown("cam-kept", "k2")]

      finished = LayoutOpening.finish(tiles, results, MapSet.new(["cam-removed"]))

      assert ["cam-failed", nil, "cam-kept", nil] = Enum.map(finished, &Map.get(&1, :camera_source_id))
      assert %{session: %{id: "k"}} = Enum.at(finished, 2)
    end

    test "a failed open replaces its camera's ended tile in place, so the failure is shown" do
      tiles = [free(0), shown("cam-a", "ended", "medium", :failed)]

      assert [%{session: nil, error: "No relay-capable camera selected"}, %{camera_source_id: "cam-a", session: nil}] =
               LayoutOpening.finish(tiles, [failed("cam-a")], MapSet.new())
    end

    test "a failed open of a camera still shown does not show it twice" do
      tiles = [free(0), shown("cam-a", "a")]

      assert [nil, "cam-a"] = ids(LayoutOpening.finish(tiles, [failed("cam-a")], MapSet.new()))
    end
  end

  # A layout of [A, B, C] loses A, then grows to eight slots whose candidates
  # are [B, C, D]; the opens answer in any order.
  test "a shifted candidate list shows every opened camera once and keeps shown ones in their slots" do
    before = [shown("cam-b", "b"), shown("cam-c", "c")]
    layout = [free(0) | before] |> LayoutOpening.keep(8)
    opened = [shown("cam-b", "b-new"), shown("cam-c", "c-new"), shown("cam-d", "d")]

    for order <- permutations(Enum.with_index(opened)) do
      placed = Enum.reduce(order, layout, fn {tile, slot}, tiles -> LayoutOpening.place(tiles, slot, tile) end)
      finished = LayoutOpening.finish(placed, opened, MapSet.new())

      shown_ids = finished |> ids() |> Enum.reject(&is_nil/1)
      assert Enum.sort(shown_ids) == ["cam-b", "cam-c", "cam-d"], inspect(order)
      assert [%{session: %{id: "b"}}, %{session: %{id: "c"}}] = Enum.slice(finished, 1, 2)
    end
  end

  test "keep turns an ended session into an opening slot" do
    assert [nil, nil] = ids(LayoutOpening.keep([shown("cam-a", "ended", "medium", :closed)], 2))
  end

  test "keep moves a shown camera out of a slot the new layout lacks" do
    tiles = [free(0), free(1), shown("cam-a", "a")]

    assert ["cam-a", nil] = ids(LayoutOpening.keep(tiles, 2))
  end

  defp shown(source_id, session_id, profile \\ "medium", status \\ :active) do
    %{
      camera_source_id: source_id,
      stream_profile_id: "#{source_id}-#{profile}",
      session: %{id: session_id, status: status}
    }
  end

  defp failed(source_id),
    do: %{camera_source_id: source_id, stream_profile_id: "#{source_id}-medium", session: nil, error: "Relay open failed"}

  defp free(slot), do: LayoutOpening.opening_tile(slot)

  defp ids(tiles), do: Enum.map(tiles, &(&1.session && &1.camera_source_id))

  defp permutations([]), do: [[]]
  defp permutations(items), do: for(item <- items, rest <- permutations(items -- [item]), do: [item | rest])
end
