defmodule ServiceRadarWebNG.DeviceGroupsTest do
  # Group paths are a user-facing format: the CSV import's device_groups column
  # names groups by path, and the settings tree and bulk picker display them.
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.DeviceGroups

  @moduletag :db_free

  describe "parse_paths/1 (CSV device_groups cell)" do
    test "splits groups on ; or | and normalizes spacing around /" do
      assert DeviceGroups.parse_paths(" Region West/Site 12 ; Entrance cameras|Region West /  Site 12 ") ==
               ["Region West / Site 12", "Entrance cameras"]
    end

    test "an empty or missing cell names no groups" do
      assert DeviceGroups.parse_paths(nil) == []
      assert DeviceGroups.parse_paths(" ; | / ") == []
    end
  end

  describe "flatten/1" do
    test "orders depth-first by name and builds paths that ids_by_path resolves case-insensitively" do
      groups = [
        group("b", "Site B", "r"),
        group("r", "Region", nil),
        group("a", "site a", "r"),
        group("c", "Closet", "a"),
        group("o", "Orphan", "missing-parent")
      ]

      nodes = DeviceGroups.flatten(groups)

      assert Enum.map(nodes, &{&1.path, &1.depth}) == [
               {"Orphan", 0},
               {"Region", 0},
               {"Region / site a", 1},
               {"Region / site a / Closet", 2},
               {"Region / Site B", 1}
             ]

      assert DeviceGroups.ids_by_path(nodes)["region / site a / closet"] == "c"
    end

    test "a path several groups answer to resolves to none of them" do
      nodes =
        DeviceGroups.flatten([
          group("n1", "North", nil),
          group("n2", "NORTH", nil),
          group("p", "A", nil),
          group("q", "B", "p"),
          group("s", "A/B", nil),
          group("t", "South", nil)
        ])

      index = DeviceGroups.ids_by_path(nodes)

      assert index[DeviceGroups.path_key("north")] == :ambiguous
      assert index[DeviceGroups.path_key("A / B")] == :ambiguous
      assert index[DeviceGroups.path_key("SOUTH")] == "t"
    end

    test "subtree_ids follows parent ids, not path prefixes" do
      nodes =
        DeviceGroups.flatten([
          group("a", "A", nil),
          group("b", "B", "a"),
          group("c", "C", "b"),
          group("s", "A / B", nil)
        ])

      assert DeviceGroups.subtree_ids(nodes, "a") == MapSet.new(["a", "b", "c"])
    end

    test "groups caught in a stored cycle are still listed, once each" do
      nodes = DeviceGroups.flatten([group("y", "Y", "x"), group("x", "X", "y")])
      assert Enum.map(nodes, &{&1.path, &1.depth}) == [{"X", 0}, {"X / Y", 1}]
    end
  end

  describe "options/1 (group pickers)" do
    test "labels groups by path and quotes each level only where two paths read alike" do
      nodes =
        DeviceGroups.flatten([
          group("a", "A", nil),
          group("b", "B", "a"),
          group("s", "A / B", nil),
          group("n", "North", nil)
        ])

      assert DeviceGroups.options(nodes) == [
               {"A", "a"},
               {~s("A" / "B"), "b"},
               {~s("A / B"), "s"},
               {"North", "n"}
             ]
    end
  end

  defp group(id, name, parent_id),
    do: %{id: id, name: name, desc: nil, type: :custom, parent_id: parent_id, member_count: 0}
end
