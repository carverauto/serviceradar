defmodule ServiceRadar.TopologyAtlasNativeTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TopologyAtlas

  @moduletag :db_free

  test "binding pages cross the native boundary and dedicated sides survive a cold read" do
    assert {:ok, builder} = TopologyAtlas.new_builder("fixture-world", 16)

    bindings = [
      {:guest, "host", 37, "tap121i0", "guest"},
      {:physical, "host", 9, "uplink", nil},
      {:tunnel, "host", 11, "wg-blue"},
      {:ambiguous, "host", 12, "lan0", nil},
      {:ambiguous, "host", nil, "", nil}
    ]

    assert :ok = TopologyAtlas.add_bindings(builder, bindings)
    assert {:error, _} = TopologyAtlas.add_bindings(builder, List.duplicate(hd(bindings), 501))
    assert {:error, _} = TopologyAtlas.add_bindings(builder, [{:tunnel, "host", 0, "wg-test"}])

    assert :ok =
             TopologyAtlas.add_positions(builder, [
               position("guest", 1_000_000, true),
               position("host", 7_000_000, true)
             ])

    edge = %{
      relation_id: "synthetic-owner",
      kind: "HOSTED_ON",
      evidence_class: "hosted-virtual",
      source_id: "guest",
      target_id: "host",
      target_if_index: 37,
      target_if_name: "tap121i0",
      telemetry_eligible: true
    }

    assert :ok = TopologyAtlas.add_relations(builder, [edge])
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert {:error, _} = TopologyAtlas.add_bindings(builder, bindings)
    assert {:ok, tile} = TopologyAtlas.tile(world, 0, 0, 0)
    assert {:ok, %{relations: [relation]}} = TopologyAtlas.tile_relations(world, tile.selection)
    assert relation.dedicated_endpoint == :target
    assert relation.target_interface_degree == 1
    assert relation.target_if_index == 37
    assert relation.source_interface_degree == 0
  end

  test "canonical mapping lifetime admission survives publication and releases after owner exit" do
    world = cold_world([position("sr:bounded-mapping.example.com", 1, true)])
    assert :ok = await_two_mapping_permits(world, System.monotonic_time(:millisecond) + 1_000)
    owner = self()

    holders =
      for epoch <- 1..2 do
        pid =
          start_supervised!(
            {Task,
             fn ->
               assert {:ok, mapping} = TopologyAtlas.new_ordinals(world, <<epoch::128>>)
               assert {:ok, %{ready: true}} = TopologyAtlas.seal_ordinals(world, mapping)
               send(owner, {:mapping_ready, self()})

               receive do
                 :release ->
                   assert {:ok, %{ready: true}} = TopologyAtlas.ordinal_info(world, mapping)

                 :cleanup ->
                   assert {:ok, true} = TopologyAtlas.release_ordinals(mapping)
               end
             end},
            id: {:mapping_holder, epoch}
          )

        assert_receive {:mapping_ready, ^pid}
        {pid, Process.monitor(pid)}
      end

    assert {:error, :busy} = TopologyAtlas.new_ordinals(world, <<3::128>>)
    [{retiring, retiring_monitor}, {retained, retained_monitor}] = holders
    send(retiring, :release)
    assert_receive {:DOWN, ^retiring_monitor, :process, ^retiring, :normal}

    assert {:ok, replacement} =
             await_mapping_reclamation(world, System.monotonic_time(:millisecond) + 1_000)

    assert {:ok, %{ready: true}} = TopologyAtlas.seal_ordinals(world, replacement)
    assert {:error, :busy} = TopologyAtlas.new_ordinals(world, <<4::128>>)
    send(retained, :cleanup)
    assert_receive {:DOWN, ^retained_monitor, :process, ^retained, :normal}
    assert {:ok, true} = TopologyAtlas.release_ordinals(replacement)
    assert :ok = await_two_mapping_permits(world, System.monotonic_time(:millisecond) + 1_000)
  end

  test "explicit ordinal release frees the permit while the caller and a copied handle stay alive" do
    world = cold_world([position("sr:released-mapping.example.com", 1, true)])
    assert :ok = await_two_mapping_permits(world, System.monotonic_time(:millisecond) + 1_000)
    parent = self()

    holder =
      spawn(fn ->
        receive do
          {:hold, mapping} ->
            receive do
              :read -> send(parent, {:copied, TopologyAtlas.ordinal_info(world, mapping)})
            end
        end
      end)

    assert {:ok, first} = TopologyAtlas.new_ordinals(world, <<1::128>>)
    assert {:ok, %{ready: true}} = TopologyAtlas.seal_ordinals(world, first)
    send(holder, {:hold, first})
    assert {:ok, second} = TopologyAtlas.new_ordinals(world, <<2::128>>)
    assert {:error, :busy} = TopologyAtlas.new_ordinals(world, <<3::128>>)

    reader = spawn(fn -> paced_ordinal_reader(parent, world, first) end)

    released =
      Enum.reduce_while(1..400, :pending, fn _, _pending ->
        send(reader, :read)

        receive do
          {:read_progress, {:ok, %{ready: true}}} ->
            case TopologyAtlas.release_ordinals(first) do
              {:ok, true} -> {:halt, :released}
              {:error, :busy} -> {:cont, :pending}
              other -> {:halt, other}
            end

          {:read_progress, {:error, reason}} when reason in [:not_ready, :busy] ->
            {:halt, {:observed, reason}}

          other ->
            {:halt, other}
        after
          2_000 ->
            {:halt, :no_progress}
        end
      end)

    assert released == :released

    post =
      Enum.reduce_while(1..400, :missing, fn _, _missing ->
        send(reader, :read)

        receive do
          {:read_progress, {:error, reason}} when reason in [:not_ready, :busy] ->
            {:halt, reason}

          {:read_progress, {:ok, _info}} ->
            {:cont, :missing}

          other ->
            {:halt, other}
        after
          2_000 ->
            {:halt, :no_progress}
        end
      end)

    assert post in [:not_ready, :busy]
    send(reader, :stop)
    assert {:ok, third} = TopologyAtlas.new_ordinals(world, <<3::128>>)
    send(holder, :read)
    assert_receive {:copied, {:error, :not_ready}}
    assert {:ok, true} = TopologyAtlas.release_ordinals(second)
    assert {:ok, true} = TopologyAtlas.release_ordinals(third)
    assert {:ok, false} = TopologyAtlas.release_ordinals(first)

    Enum.each(1..6, fn epoch ->
      assert {:ok, mapping} = TopologyAtlas.new_ordinals(world, <<epoch::128>>)
      assert {:ok, true} = TopologyAtlas.release_ordinals(mapping)
    end)
  end

  test "canonical mapping ABI preserves unsigned ordinals and seals partial world coverage" do
    nodes =
      for n <- 1..4, do: Map.put(position("sr:ordinal-#{n}.example.com", n, true), :min_zoom, 24)

    world = cold_world(nodes, 24)
    assert :ok = await_two_mapping_permits(world, System.monotonic_time(:millisecond) + 1_000)
    dictionary = <<255::128>>
    assert {:ok, mapping} = TopologyAtlas.new_ordinals(world, dictionary)
    assert {:error, :not_ready} = TopologyAtlas.device_ordinals(world, mapping, [])

    assert {:ok, %{ready: false, mapped: 2, total: 4, dictionary_epoch: ^dictionary}} =
             TopologyAtlas.apply_ordinals(world, mapping, [
               {Enum.at(nodes, 0).device_id, 4_294_967_295},
               {Enum.at(nodes, 2).device_id, 2_147_483_648},
               {"sr:outside-world.example.com", 7}
             ])

    assert {:error, :bitmap_budget} =
             TopologyAtlas.apply_ordinals(world, mapping, List.duplicate({"synthetic", 1}, 501))

    assert {:ok, %{ready: true, mapped: 2}} = TopologyAtlas.seal_ordinals(world, mapping)

    assert {:ok, [4_294_967_295, 0, 2_147_483_648, 0]} =
             TopologyAtlas.device_ordinals(world, mapping, Enum.map(nodes, & &1.device_id))

    assert {:ok, leaf_tile} = TopologyAtlas.tile(world, 24, 1, 1)

    assert {:ok, [4_294_967_295]} =
             TopologyAtlas.tile_device_ordinals(world, mapping, leaf_tile.selection)

    assert {:error, :sealed} = TopologyAtlas.apply_ordinals(world, mapping, [])
    assert {:ok, tile} = TopologyAtlas.tile(world, 0, 0, 0)
    aggregate = Enum.find(tile.glyphs, &(&1.kind == :aggregate))

    assert {:ok, selection} =
             TopologyAtlas.aggregate_selection(world, tile.selection, aggregate.id)

    assert {:ok, portable} =
             TopologyAtlas.aggregate_ordinals(world, mapping, selection, 8 * 1024 * 1024, 1000)

    assert is_binary(portable) and byte_size(portable) > 0

    assert {:ok, ^portable} =
             TopologyAtlas.aggregate_ordinals(
               world,
               mapping,
               selection,
               byte_size(portable),
               1000
             )

    assert {:error, :bitmap_budget} =
             TopologyAtlas.aggregate_ordinals(
               world,
               mapping,
               selection,
               byte_size(portable) - 1,
               1000
             )

    assert {:error, :invalid_request} =
             TopologyAtlas.aggregate_ordinals(world, mapping, selection, 8 * 1024 * 1024, 1001)

    other = cold_world([])
    assert {:error, :stale_revision} = TopologyAtlas.ordinal_info(other, mapping)
    assert {:ok, other_tile} = TopologyAtlas.tile(other, 0, 0, 0)

    assert {:error, :stale_revision} =
             TopologyAtlas.tile_device_ordinals(world, mapping, other_tile.selection)

    assert {:ok, true} = TopologyAtlas.release_ordinals(mapping)
  end

  test "packaged native world consumes a bounded builder and excludes inactive reservations" do
    a = position("sr:host0001.example.com", 100, true)
    b = position("sr:host0002.example.com", 200, false)

    assert {:ok, builder} = TopologyAtlas.new_builder("synthetic-native-layout", 16)
    oversized = for index <- 1..501, do: position("sr:host#{index}.example.com", index, true)
    assert {:error, _} = TopologyAtlas.add_positions(builder, oversized)
    assert :ok = TopologyAtlas.add_positions(builder, [a, b])
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert {:error, _} = TopologyAtlas.finish_world(builder)

    assert {:ok, %{node_count: 1, relation_count: 0, extent: 16_777_216}} =
             TopologyAtlas.world_info(world)

    assert {:ok, %{device_id: "sr:host0001.example.com", x: 100, y: 100}} =
             TopologyAtlas.search(world, a.device_id)

    assert {:error, :not_found} = TopologyAtlas.search(world, b.device_id)

    assert {:ok,
            %{
              device_count: 1,
              glyphs: [%{id: "sr:host0001.example.com", count: 1, kind: :device}],
              edges: []
            }} =
             TopologyAtlas.tile(world, 0, 0, 0)

    assert {:error, :invalid_tile} = TopologyAtlas.tile(world, 0, 0, 0, %{nodes: 129, edges: 256})
  end

  test "packaged detail cursors and selectors preserve persisted relation bindings" do
    positions =
      for index <- 1..67 do
        "sr:detail#{index}.example.com"
        |> position(
          if(index <= 2, do: 1_000_000 + (index - 1) * 3_000_000, else: 8_000_000 + index * 100),
          true
        )
        |> Map.put(:min_zoom, if(index <= 2, do: 0, else: 8))
      end

    [a, b, c | _] = positions

    bindings = [
      %{
        relation_id: "synthetic-link-b",
        source_id: a.device_id,
        target_id: b.device_id,
        evidence_class: "direct-physical",
        role: "backbone",
        source_if_index: 17,
        source_if_name: "port17",
        target_if_index: 29,
        target_if_name: "port29"
      },
      %{
        relation_id: "synthetic-link-a",
        source_id: b.device_id,
        target_id: c.device_id,
        evidence_class: "hosted",
        role: "attachment",
        source_if_index: 29,
        source_if_name: "port29",
        target_if_index: 47,
        target_if_name: "port47"
      }
    ]

    loop_binding = %{
      relation_id: "synthetic-loop",
      source_id: c.device_id,
      target_id: c.device_id,
      source_if_index: 47,
      target_if_index: 47,
      evidence_class: "observed"
    }

    assert {:ok, builder} = TopologyAtlas.new_builder("synthetic-detail-layout", 16)
    assert :ok = TopologyAtlas.add_positions(builder, positions)
    assert :ok = TopologyAtlas.add_relations(builder, bindings ++ [loop_binding])
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert {:ok, tile} = TopologyAtlas.tile(world, 0, 0, 0, %{nodes: 9, edges: 256})
    assert is_reference(tile.selection)
    assert tile.selection_bytes > 0
    aggregate = Enum.find(tile.glyphs, &(&1.kind == :aggregate))

    assert {:ok, selection} =
             TopologyAtlas.aggregate_selection(world, tile.selection, aggregate.id)

    assert {:ok, %{member_count: count, retained_bytes: bytes}} =
             TopologyAtlas.aggregate_info(selection)

    assert bytes > 0
    assert count == aggregate.count
    assert count > 1

    assert {:ok, %{nodes: first_members, next_cursor: member_cursor}} =
             TopologyAtlas.detail(world, {:aggregate_members, selection})

    assert length(first_members) == 64
    assert is_map(member_cursor)

    assert {:ok, %{nodes: last_members, next_cursor: nil}} =
             TopologyAtlas.detail(world, {:aggregate_members, selection}, member_cursor)

    members = first_members ++ last_members

    assert length(members) == count

    assert MapSet.subset?(
             MapSet.new(members, & &1.device_id),
             MapSet.new(Enum.drop(positions, 2), & &1.device_id)
           )

    scope = {:component_members, "synthetic-component"}
    assert {:ok, first} = TopologyAtlas.detail(world, scope)
    assert length(first.nodes) == 64
    assert is_map(first.next_cursor)

    assert {:ok, %{nodes: remaining, next_cursor: nil}} =
             TopologyAtlas.detail(world, scope, first.next_cursor)

    assert length(remaining) == 3

    assert MapSet.new(Enum.map(first.nodes ++ remaining, & &1.device_id)) ==
             MapSet.new(Enum.map(positions, & &1.device_id))

    assert {:ok, %{nodes: neighbors, relations: [relation], incident_relations: 1}} =
             TopologyAtlas.detail(world, {:neighborhood, a.device_id})

    assert Enum.at(neighbors, relation.source).device_id == a.device_id
    assert Enum.at(neighbors, relation.target).device_id == b.device_id
    assert relation.evidence_class == "direct-physical"
    assert relation.role == "backbone"

    assert {:error, :invalid_cursor} =
             TopologyAtlas.detail(world, {:neighborhood, a.device_id}, %{})

    assert {:error, :invalid_request} = TopologyAtlas.detail(world, {:unsupported, a.device_id})

    assert {:ok, %{relations: [first_binding], total_rendered_relations: 2, next_cursor: next}} =
             TopologyAtlas.tile_relations(world, tile.selection, nil, 1)

    assert is_map(next)

    assert {:ok, %{relations: [second_binding], total_rendered_relations: 2, next_cursor: tail}} =
             TopologyAtlas.tile_relations(world, tile.selection, next, 1)

    if tail do
      assert {:ok, %{relations: [], next_cursor: nil}} =
               TopologyAtlas.tile_relations(world, tile.selection, tail, 1)
    end

    # Role-bound and nonphysical relations remain inspectable but do not enter
    # the physical-interface attribution index.
    selected = [first_binding, second_binding]

    selected_by_id = Map.new(selected, &{&1.relation_id, &1})
    assert selected_by_id["synthetic-link-b"].source_interface_degree == 0
    assert selected_by_id["synthetic-link-b"].target_interface_degree == 0
    assert selected_by_id["synthetic-link-a"].source_interface_degree == 0
    assert selected_by_id["synthetic-link-a"].target_interface_degree == 0

    for {binding, class} <- Enum.zip(bindings, ["backbone", "hosted"]) do
      assert {:ok, %{relation: picked, topology_class: ^class, nodes: [source, target]}} =
               TopologyAtlas.relation(world, binding.relation_id)

      assert Map.take(picked, Map.keys(binding)) == binding
      assert source == Enum.find(positions, &(&1.device_id == binding.source_id))
      assert target == Enum.find(positions, &(&1.device_id == binding.target_id))

      row = Map.fetch!(selected_by_id, binding.relation_id)
      assert Map.take(row, Map.keys(binding)) == binding
      assert row.reversed == false
      assert Enum.at(tile.glyphs, row.source_glyph).id == binding.source_id
      assert Enum.any?(tile.edges, &(&1.id == row.rendered_edge_id))
    end

    assert {:error, :not_found} = TopologyAtlas.relation(world, "synthetic-missing-link")
    assert {:ok, %{nodes: [^c, ^c]}} = TopologyAtlas.relation(world, loop_binding.relation_id)
    assert {:error, :invalid_identity} = TopologyAtlas.relation(world, nil)
    assert {:error, :invalid_identity} = TopologyAtlas.relation(world, "")

    assert {:ok, empty_builder} = TopologyAtlas.new_builder("synthetic-detail-layout", 16)
    assert {:ok, empty_world} = TopologyAtlas.finish_world(empty_builder)
    assert {:error, :stale_revision} = TopologyAtlas.tile_relations(empty_world, tile.selection)

    assert {:error, :stale_revision} =
             TopologyAtlas.detail(empty_world, {:aggregate_members, selection})
  end

  test "packaged bundle picking resolves rendered IDs and carries typed scene cursors" do
    a = "sr:bundle-a.example.com" |> position(100, true) |> Map.put(:component_z, 0)

    b =
      "sr:bundle-b.example.com"
      |> position(16_000_000, true)
      |> Map.merge(%{y: 100, component_z: 0})

    relations =
      for index <- 1..257 do
        %{
          relation_id: "invented-bundle-link-#{index}",
          source_id: a.device_id,
          target_id: b.device_id,
          evidence_class: "direct-physical",
          role: "backbone"
        }
      end

    assert {:ok, builder} = TopologyAtlas.new_builder("invented-bundle-layout", 16)
    assert :ok = TopologyAtlas.add_positions(builder, [a, b])
    assert :ok = TopologyAtlas.add_relations(builder, relations)
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert {:ok, %{edges: [edge], glyphs: glyphs} = tile} = TopologyAtlas.tile(world, 2, 1, 0)
    assert {:error, :not_found} = TopologyAtlas.relation(world, edge.id)
    assert {:ok, info} = TopologyAtlas.bundle_info(world, tile.selection, edge.id)
    assert info.id == edge.id
    assert info.relation_count == 257
    assert info.source == Enum.at(glyphs, edge.source)
    assert info.target == Enum.at(glyphs, edge.target)
    assert info.source.kind == :boundary
    assert info.target.kind == :boundary
    assert info.last_seen == nil

    assert {:ok, first} = TopologyAtlas.bundle_detail(world, tile.selection, edge.id)
    assert first.total_relations == 257
    assert length(first.relations) == 256

    assert %{world_revision: world_revision, scope_revision: scope_revision, offset: offset} =
             first.next_cursor

    assert byte_size(world_revision) == 64 and byte_size(scope_revision) == 64
    assert is_integer(offset) and offset > 0

    assert {:ok, last} =
             TopologyAtlas.bundle_detail(world, tile.selection, edge.id, first.next_cursor)

    assert last.next_cursor == nil
    assert length(last.relations) == 1

    assert MapSet.new(Enum.map(first.relations ++ last.relations, & &1.id)) ==
             MapSet.new(Enum.map(relations, & &1.relation_id))

    for page <- [first, last], row <- page.relations do
      assert Enum.at(page.nodes, row.source).device_id == a.device_id
      assert Enum.at(page.nodes, row.target).device_id == b.device_id
      assert row.evidence_class == "direct-physical"
      assert row.role == "backbone"
    end

    assert {:error, :invalid_cursor} =
             TopologyAtlas.bundle_detail(world, tile.selection, edge.id, %{offset: 1})

    assert {:error, :invalid_cursor} =
             TopologyAtlas.bundle_detail(world, tile.selection, edge.id, %{
               first.next_cursor
               | offset: 4_294_967_296
             })

    assert {:error, :not_found} =
             TopologyAtlas.bundle_info(world, tile.selection, "invented-missing-bundle")

    assert {:error, :invalid_identity} = TopologyAtlas.bundle_detail(world, tile.selection, nil)
  end

  test "bundle info reports a stored observation time only when every member shares it" do
    a = corner("sr:seen-a.example.com", 100, 100)
    b = corner("sr:seen-b.example.com", 8_000_000, 100)
    c = corner("sr:seen-c.example.com", 100, 8_000_000)
    d = corner("sr:seen-d.example.com", 8_000_000, 8_000_000)
    e = corner("sr:seen-e.example.com", 4_000_000, 4_000_000)

    relations = [
      observed("invented-shared-1", a, b, 1, "2020-01-01T00:00:00Z"),
      observed("invented-shared-2", a, b, 2, "2020-01-01T00:00:00Z"),
      observed("invented-mixed-1", b, c, 1, "2020-01-01T00:00:00Z"),
      observed("invented-mixed-2", b, c, 2, "2024-02-01T00:00:00Z"),
      observed("invented-single", c, d, 1, "2024-06-01T00:00:00Z"),
      observed("invented-blank-1", d, e, 1, ""),
      observed("invented-blank-2", d, e, 2, nil)
    ]

    assert {:ok, builder} = TopologyAtlas.new_builder("invented-observation-layout", 16)
    assert :ok = TopologyAtlas.add_positions(builder, [a, b, c, d, e])
    assert :ok = TopologyAtlas.add_relations(builder, relations)
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert {:ok, %{edges: edges} = tile} = TopologyAtlas.tile(world, 0, 0, 0)

    observed_times =
      Map.new(edges, fn edge ->
        assert {:ok, info} = TopologyAtlas.bundle_info(world, tile.selection, edge.id)
        assert {:ok, page} = TopologyAtlas.bundle_detail(world, tile.selection, edge.id)
        assert page.total_relations == length(page.relations)
        {MapSet.new(Enum.map(page.relations, & &1.id)), info.last_seen}
      end)

    assert observed_times[MapSet.new(["invented-shared-1", "invented-shared-2"])] ==
             "2020-01-01T00:00:00Z"

    assert observed_times[MapSet.new(["invented-mixed-1", "invented-mixed-2"])] == nil
    assert observed_times[MapSet.new(["invented-single"])] == "2024-06-01T00:00:00Z"
    assert observed_times[MapSet.new(["invented-blank-1", "invented-blank-2"])] == nil
  end

  test "packaged health updates are atomic, revision-bound, and separate from tile geometry" do
    a = position("sr:health-a.example.com", 1_000_000, true)
    b = position("sr:health-b.example.com", 7_000_000, true)
    c = position("sr:health-c.example.com", 6_000_000, true)
    world = cold_world([a, b])
    epoch = 0xFEDCBA9876543210
    assert {:ok, health} = TopologyAtlas.new_health(world, epoch)

    assert {:ok, %{epoch: "fedcba9876543210", observed: 0, total: 2, retained_bytes: bytes}} =
             TopologyAtlas.health_info(world, health)

    assert bytes > 0
    assert {:ok, %{ids: [id], next_cursor: cursor}} = TopologyAtlas.device_ids_page(world, nil, 1)

    assert {:ok, %{ids: [other], next_cursor: nil}} =
             TopologyAtlas.device_ids_page(world, cursor, 1)

    assert MapSet.new([id, other]) == MapSet.new([a.device_id, b.device_id])
    assert {:ok, tile} = TopologyAtlas.tile(world, 0, 0, 0)

    assert {:ok, %{applied: 2, revision: 1}} =
             TopologyAtlas.apply_health(world, health, 9, [
               %{device_id: a.device_id, state: :unavailable},
               %{device_id: b.device_id, state: :healthy}
             ])

    assert {:error, :invalid_request} =
             TopologyAtlas.apply_health(world, health, 10, [
               %{device_id: a.device_id, state: :healthy},
               %{device_id: b.device_id, state: :invalid}
             ])

    assert {:ok, status} = TopologyAtlas.tile_health(world, health, tile.selection)
    assert status.epoch == "fedcba9876543210"
    assert status.revision == 1
    assert status.observation_sequence == 9
    assert status.tile_revision == tile.revision
    by_id = Map.new(status.glyphs, &{&1.id, &1.counts})
    assert by_id[a.device_id] == %{healthy: 0, unavailable: 1, unknown: 0, observed: 1, total: 1}
    assert by_id[b.device_id] == %{healthy: 1, unavailable: 0, unknown: 0, observed: 1, total: 1}
    assert {:ok, %{revision: same_revision}} = TopologyAtlas.tile(world, 0, 0, 0)
    assert same_revision == tile.revision

    replacement = cold_world([a, c])
    assert {:error, :stale_revision} = TopologyAtlas.health_info(replacement, health)
    assert {:error, :stale_revision} = TopologyAtlas.device_ids_page(replacement, cursor, 1)
    assert {:ok, rebased} = TopologyAtlas.rebase_health(world, health, replacement, epoch)

    assert {:ok, %{epoch: "fedcba9876543210", observed: 1, total: 2}} =
             TopologyAtlas.health_info(replacement, rebased)

    assert {:ok, replacement_tile} = TopologyAtlas.tile(replacement, 0, 0, 0)

    assert {:ok, replacement_health} =
             TopologyAtlas.tile_health(replacement, rebased, replacement_tile.selection)

    replacement_by_id = Map.new(replacement_health.glyphs, &{&1.id, &1.counts})
    assert replacement_by_id[a.device_id].unavailable == 1

    assert replacement_by_id[c.device_id] == %{
             healthy: 0,
             unavailable: 0,
             unknown: 1,
             observed: 0,
             total: 1
           }
  end

  test "health rows preserve the exact mixed tile glyph order used by binary overlays" do
    leaf = corner("sr:ordered-leaf.example.com", 5_000_000, 1_000_000)
    left = corner("sr:ordered-left.example.com", 1, 3_000_000)
    right = corner("sr:ordered-right.example.com", 16_000_000, 3_000_000)

    clustered =
      for n <- 1..5 do
        "sr:ordered-cluster-#{n}.example.com"
        |> corner(6_000_000 + n, 2_000_000)
        |> Map.put(:min_zoom, 24)
      end

    relation = %{
      relation_id: "invented-ordered-crossing",
      source_id: left.device_id,
      target_id: right.device_id,
      evidence_class: "direct-physical"
    }

    assert {:ok, builder} = TopologyAtlas.new_builder("synthetic-order-layout", 16)
    assert :ok = TopologyAtlas.add_positions(builder, [leaf, left, right | clustered])
    assert :ok = TopologyAtlas.add_relations(builder, [relation])
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert {:ok, tile} = TopologyAtlas.tile(world, 2, 1, 0)
    assert MapSet.new(tile.glyphs, & &1.kind) == MapSet.new([:device, :aggregate, :boundary])
    assert {:ok, health} = TopologyAtlas.new_health(world, 1)

    assert {:ok, _} =
             TopologyAtlas.apply_health(world, health, 1, [
               %{device_id: leaf.device_id, state: :healthy},
               %{device_id: hd(clustered).device_id, state: :unavailable}
             ])

    assert {:ok, rows} = TopologyAtlas.tile_health(world, health, tile.selection)
    assert Enum.map(rows.glyphs, & &1.id) == Enum.map(tile.glyphs, & &1.id)
    assert rows.tile_revision == tile.revision

    for {glyph, row} <- Enum.zip(tile.glyphs, rows.glyphs) do
      case glyph.kind do
        :device -> assert row.counts.healthy == 1 and row.counts.total == 1
        :aggregate -> assert row.counts.unavailable == 1 and row.counts.total == 5
        :boundary -> assert row.counts.total == 0
      end
    end
  end

  test "packaged aggregate profile recovers a descriptor budget failure without truncating identity" do
    id = "sr:" <> String.duplicate("x", 1_048_576)
    world = cold_world([position(id, 100, true)])
    assert {:error, :selection_budget_exceeded} = TopologyAtlas.tile(world, 0, 0, 0)

    assert {:ok, %{profile: :aggregate_only, glyphs: [%{kind: :aggregate, count: 1}]} = tile} =
             TopologyAtlas.tile(world, 0, 0, 0, %{
               nodes: 128,
               edges: 256,
               profile: :aggregate_only
             })

    assert tile.selection_bytes < 4096
    assert {:ok, %{device_id: ^id}} = TopologyAtlas.search(world, id)
  end

  # Eight admitted Atlas queries project aggregates at once, but only two
  # aggregate exports may run natively. Each caller must share those readers
  # within its own budget rather than fail the whole view on contention.
  test "concurrent aggregate exports share the two ordinal readers within their budget" do
    nodes =
      for n <- 0..49_999 do
        Map.merge(position("sr:shared-reader-#{n}.example.com", 0, true), %{
          x: rem(n, 256) * 200,
          y: div(n, 256) * 200,
          min_zoom: 24
        })
      end

    assert {:ok, builder} = TopologyAtlas.new_builder("synthetic-shared-reader-layout", 16)

    for batch <- Enum.chunk_every(nodes, 500) do
      assert :ok = TopologyAtlas.add_positions(builder, batch)
    end

    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    assert :ok = await_two_mapping_permits(world, System.monotonic_time(:millisecond) + 1_000)
    assert {:ok, mapping} = TopologyAtlas.new_ordinals(world, <<77::128>>)
    on_exit(fn -> TopologyAtlas.release_ordinals(mapping) end)

    pages = nodes |> Enum.with_index(1) |> Enum.chunk_every(500) |> Enum.with_index()

    for {batch, page} <- pages do
      rows = Enum.map(batch, fn {node, ordinal} -> {node.device_id, ordinal} end)
      assert {:ok, %{mapped: mapped}} = TopologyAtlas.apply_ordinals(world, mapping, rows)
      assert mapped == (page + 1) * 500
    end

    assert {:ok, %{ready: true, mapped: 50_000}} = TopologyAtlas.seal_ordinals(world, mapping)
    assert {:ok, tile} = TopologyAtlas.tile(world, 0, 0, 0)
    aggregates = for %{kind: :aggregate, id: id} <- tile.glyphs, do: id
    assert aggregates != []

    selections =
      for id <- aggregates do
        assert {:ok, selection} = TopologyAtlas.aggregate_selection(world, tile.selection, id)
        selection
      end

    # Exported alone, nothing contends; these are the expected memberships.
    expected =
      for selection <- selections do
        assert {:ok, bytes} =
                 TopologyAtlas.aggregate_ordinals(world, mapping, selection, 8_388_608, 1_000)

        bytes
      end

    results =
      1..8
      |> Enum.map(fn _query ->
        Task.async(fn ->
          for _round <- 1..8, selection <- selections do
            TopologyAtlas.aggregate_ordinals(world, mapping, selection, 8_388_608, 1_000)
          end
        end)
      end)
      |> Task.await_many(30_000)

    assert Enum.reject(List.flatten(results), &match?({:ok, _}, &1)) == []
    exported = expected |> Enum.map(&{:ok, &1}) |> List.duplicate(8) |> List.flatten()
    assert results == List.duplicate(exported, 8)
  end

  defp paced_ordinal_reader(parent, world, mapping) do
    receive do
      :stop ->
        send(parent, {:read_progress, :stopped})

      :read ->
        send(parent, {:read_progress, TopologyAtlas.ordinal_info(world, mapping)})
        paced_ordinal_reader(parent, world, mapping)
    end
  end

  defp await_two_mapping_permits(world, deadline) do
    case TopologyAtlas.new_ordinals(world, <<9::128>>) do
      {:ok, first} ->
        case TopologyAtlas.new_ordinals(world, <<10::128>>) do
          {:ok, second} ->
            assert {:ok, true} = TopologyAtlas.release_ordinals(first)
            assert {:ok, true} = TopologyAtlas.release_ordinals(second)
            :ok

          {:error, :busy} ->
            assert {:ok, true} = TopologyAtlas.release_ordinals(first)
            retry_mapping_permits(world, deadline)

          other ->
            TopologyAtlas.release_ordinals(first)
            flunk("mapping permit probe failed: #{inspect(other)}")
        end

      {:error, :busy} ->
        retry_mapping_permits(world, deadline)

      other ->
        flunk("mapping permit probe failed: #{inspect(other)}")
    end
  end

  defp retry_mapping_permits(world, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      receive do
      after
        1 -> await_two_mapping_permits(world, deadline)
      end
    else
      flunk("ordinal mapping permits stayed busy")
    end
  end

  defp await_mapping_reclamation(world, deadline) do
    case TopologyAtlas.new_ordinals(world, <<3::128>>) do
      {:error, :busy} = error ->
        if System.monotonic_time(:millisecond) < deadline do
          # Native destruction may finish after the owning BEAM process exits.
          receive do
          after
            1 -> await_mapping_reclamation(world, deadline)
          end
        else
          error
        end

      result ->
        result
    end
  end

  defp cold_world(positions, zmax \\ 16) do
    assert {:ok, builder} = TopologyAtlas.new_builder("synthetic-health-layout", zmax)
    assert :ok = TopologyAtlas.add_positions(builder, positions)
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    world
  end

  defp corner(id, x, y) do
    id
    |> position(x, true)
    |> Map.merge(%{y: y, component_z: 0, component_x: 0, component_y: 0})
  end

  defp observed(id, source, target, port, last_seen) do
    %{
      relation_id: id,
      source_id: source.device_id,
      target_id: target.device_id,
      evidence_class: "endpoint-attachment",
      kind: "ATTACHED_TO",
      source_if_index: port,
      source_if_name: "p#{port}",
      target_if_index: port,
      target_if_name: "p#{port}",
      last_seen: last_seen
    }
  end

  defp position(id, coordinate, active) do
    %{
      device_id: id,
      label: "Synthetic device",
      x: coordinate,
      y: coordinate,
      min_zoom: 0,
      parent_id: nil,
      component_id: "synthetic-component",
      component_z: 1,
      component_x: 0,
      component_y: 0,
      placement_depth: 4,
      active: active
    }
  end
end
