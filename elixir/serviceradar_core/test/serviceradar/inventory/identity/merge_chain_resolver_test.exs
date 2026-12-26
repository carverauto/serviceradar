defmodule ServiceRadar.Inventory.Identity.MergeChainResolverTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Identity.MergeChainResolver

  describe "walk/3" do
    test "returns :unchanged when start node has no outgoing merge edge" do
      assert :unchanged = MergeChainResolver.walk("sr:chain-a", %{})
      assert :unchanged = MergeChainResolver.walk("sr:chain-a", %{"sr:chain-b" => "sr:chain-c"})
    end

    test "resolves single-hop and multi-hop chains in traversal order" do
      assert {:ok, "sr:chain-b", ["sr:chain-a", "sr:chain-b"]} =
               MergeChainResolver.walk("sr:chain-a", %{"sr:chain-a" => "sr:chain-b"})

      edges = %{
        "sr:chain-a" => "sr:chain-b",
        "sr:chain-b" => "sr:chain-c",
        "sr:chain-c" => "sr:chain-d"
      }

      assert {:ok, "sr:chain-d", ["sr:chain-a", "sr:chain-b", "sr:chain-c", "sr:chain-d"]} =
               MergeChainResolver.walk("sr:chain-a", edges)
    end

    test "detects self-loops, 2-cycles, 3-cycles, and lasso cycles with ordered path" do
      assert {:error, {:cycle_detected, ["sr:chain-a", "sr:chain-a"]}} =
               MergeChainResolver.walk("sr:chain-a", %{"sr:chain-a" => "sr:chain-a"})

      assert {:error, {:cycle_detected, ["sr:chain-a", "sr:chain-b", "sr:chain-a"]}} =
               MergeChainResolver.walk("sr:chain-a", %{
                 "sr:chain-a" => "sr:chain-b",
                 "sr:chain-b" => "sr:chain-a"
               })

      assert {:error, {:cycle_detected, ["sr:chain-a", "sr:chain-b", "sr:chain-c", "sr:chain-a"]}} =
               MergeChainResolver.walk("sr:chain-a", %{
                 "sr:chain-a" => "sr:chain-b",
                 "sr:chain-b" => "sr:chain-c",
                 "sr:chain-c" => "sr:chain-a"
               })

      assert {:error, {:cycle_detected, ["sr:chain-a", "sr:chain-b", "sr:chain-c", "sr:chain-b"]}} =
               MergeChainResolver.walk("sr:chain-a", %{
                 "sr:chain-a" => "sr:chain-b",
                 "sr:chain-b" => "sr:chain-c",
                 "sr:chain-c" => "sr:chain-b"
               })
    end

    test "enforces exact max_depth boundary and reports cycle before depth exhaustion" do
      two_hop_edges = %{
        "sr:chain-a" => "sr:chain-b",
        "sr:chain-b" => "sr:chain-c"
      }

      assert {:ok, "sr:chain-c", ["sr:chain-a", "sr:chain-b", "sr:chain-c"]} =
               MergeChainResolver.walk("sr:chain-a", two_hop_edges, max_depth: 2)

      three_hop_edges = Map.put(two_hop_edges, "sr:chain-c", "sr:chain-d")

      assert {:error,
              {:max_depth_exceeded, ["sr:chain-a", "sr:chain-b", "sr:chain-c", "sr:chain-d"]}} =
               MergeChainResolver.walk("sr:chain-a", three_hop_edges, max_depth: 2)

      cycle_on_cap_plus_one = Map.put(two_hop_edges, "sr:chain-c", "sr:chain-a")

      assert {:error, {:cycle_detected, ["sr:chain-a", "sr:chain-b", "sr:chain-c", "sr:chain-a"]}} =
               MergeChainResolver.walk("sr:chain-a", cycle_on_cap_plus_one, max_depth: 2)
    end

    test "rejects invalid device IDs and invalid max_depth values" do
      assert {:error, :invalid_device_id} = MergeChainResolver.walk("", %{})
      assert {:error, :invalid_device_id} = MergeChainResolver.walk(nil, %{})
      assert {:error, :invalid_device_id} = MergeChainResolver.walk(123, %{})

      assert {:error, :invalid_max_depth} =
               MergeChainResolver.walk("sr:chain-a", %{}, max_depth: 0)

      assert {:error, :invalid_max_depth} =
               MergeChainResolver.walk("sr:chain-a", %{}, max_depth: -2)

      assert {:error, :invalid_max_depth} =
               MergeChainResolver.walk("sr:chain-a", %{}, max_depth: "16")
    end
  end
end
