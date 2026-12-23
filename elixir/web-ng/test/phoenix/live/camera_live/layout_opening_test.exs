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

  describe "show_candidates/3" do
    test "names each camera in its own slot, around the live, repeated and removed ones" do
      tiles = [free(0), shown("cam-live", "live"), free(2), free(3)]
      candidates = Enum.map(["cam-a", "cam-b", "cam-removed", "cam-live"], &candidate/1)

      named = LayoutOpening.show_candidates(tiles, candidates, MapSet.new(["cam-removed"]))

      assert ["cam-a", "cam-live", "cam-b", nil] = camera_ids(named)
      assert %{session: %{id: "live"}} = Enum.at(named, 1)
      assert %{session: nil, error: "Opening camera relay", label: "Label cam-a"} = hd(named)
    end

    test "a camera without a free slot leaves the page as it is" do
      tiles = [shown("cam-live", "live")]

      assert LayoutOpening.show_candidates(tiles, [candidate("cam-a")], MapSet.new()) == tiles
    end

    test "each opened camera takes over the viewport that named it" do
      named = named(["cam-a", "cam-b"], [free(0), free(1)])

      assert [nil, "cam-b"] = ids(LayoutOpening.place(named, 1, shown("cam-b", "b")))
    end

    test "a camera that failed with no camera left shows its failure in the viewport that named it" do
      named = named(["cam-a", "cam-b"], [free(0), free(1)])

      assert %{camera_source_id: "cam-b", error: "Relay open failed"} =
               named |> LayoutOpening.place(1, failed("cam-b")) |> Enum.at(1)
    end

    test "a failed open never replaces its camera's live viewport" do
      tiles = [shown("cam-a", "a"), free(1)]

      assert LayoutOpening.place(tiles, 1, failed("cam-a")) == tiles
    end

    test "a named camera that was replaced, or never opened, is gone when the layout finishes" do
      named = named(["cam-a", "cam-b"], [free(0), free(1)])

      assert ["cam-spare", "cam-b"] =
               named |> LayoutOpening.finish([shown("cam-spare", "s"), failed("cam-b")], MapSet.new()) |> camera_ids()

      assert [nil, "cam-b"] = named |> LayoutOpening.finish([shown("cam-b", "b")], MapSet.new()) |> camera_ids()
    end
  end

  describe "show_spare/4" do
    test "names the spare in the viewport that named the camera which failed in its slot" do
      # cam-a is opened for slot 0, which a live camera holds, so it is named elsewhere.
      named = named(["cam-a", "cam-b"], [shown("cam-live", "live"), free(1), free(2)])

      spared = LayoutOpening.show_spare(named, 0, candidate("cam-spare"), MapSet.new())

      assert ["cam-live", "cam-b", "cam-spare"] = camera_ids(spared)
      assert %{session: nil, label: "Label cam-spare"} = Enum.at(spared, 2)
      respared = LayoutOpening.show_spare(spared, 0, candidate("cam-next"), MapSet.new())
      assert ["cam-live", "cam-b", "cam-next"] = camera_ids(respared)
    end

    test "a spare already shown or removed is not named twice, and the failed camera is no longer named" do
      named = named(["cam-a"], [free(0), shown("cam-live", "live")])

      for {spare, removed} <- [{"cam-live", MapSet.new()}, {"cam-gone", MapSet.new(["cam-gone"])}] do
        spared = LayoutOpening.show_spare(named, 0, candidate(spare), removed)

        assert [nil, "cam-live"] = camera_ids(spared)
        assert %{session: %{id: "live"}} = Enum.at(spared, 1)
      end
    end

    test "never replaces a live viewport" do
      tiles = [shown("cam-live", "live")]

      assert LayoutOpening.show_spare(tiles, 0, candidate("cam-spare"), MapSet.new()) == tiles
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
    layout = LayoutOpening.keep([free(0) | before], 8)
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

  defp candidate(source_id) do
    %{camera_source_id: source_id, stream_profile_id: "#{source_id}-medium", label: "Label #{source_id}", session: nil}
  end

  defp named(source_ids, tiles) do
    LayoutOpening.show_candidates(tiles, Enum.map(source_ids, &candidate/1), MapSet.new())
  end

  defp free(slot), do: LayoutOpening.opening_tile(slot)

  defp camera_ids(tiles), do: Enum.map(tiles, &Map.get(&1, :camera_source_id))

  defp ids(tiles), do: Enum.map(tiles, &(&1.session && &1.camera_source_id))

  defp permutations([]), do: [[]]
  defp permutations(items), do: for(item <- items, rest <- permutations(items -- [item]), do: [item | rest])
end
