defmodule ServiceRadarWebNG.Topology.WorldTileTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Topology.TileControl
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldDetails
  alias ServiceRadarWebNG.Topology.WorldFlow
  alias ServiceRadarWebNG.Topology.WorldOverlay
  alias ServiceRadarWebNG.Topology.WorldOverlayReader
  alias ServiceRadarWebNG.Topology.WorldTile
  alias ServiceRadarWebNG.Topology.WorldTileTest.Upstream

  @moduletag :db_free
  @version "00000000-0000-4000-8000-000000000478"

  test "installed geometry serves real encoded receipts and exact relation selectors across publications" do
    {:ok, _applications} = Application.ensure_all_started(:phoenix_pubsub)
    pubsub = __MODULE__.PubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})
    tasks = start_supervised!({Task.Supervisor, max_children: 4})
    cache = start_supervised!({WorldCache, task_supervisor: tasks, pubsub: pubsub})
    world = world()
    {:ok, root} = TileKey.new(@version, 0, 0, 0)
    {:ok, child} = TileKey.new(@version, 3, 0, 0)
    manifest = %{layout_version: @version, generation: 1, zmax: 16}
    assert {:ok, prepared} = WorldTile.build(world, root)
    assert <<"ARROW1", _rest::binary>> = prepared.payload
    assert byte_size(prepared.payload) <= 262_144
    assert {:ok, _revision} = TileKey.content_revision(prepared.revision)
    assert :ok = WorldCache.install(world, manifest, prepared(world, manifest), cache)
    assert {:ok, first} = WorldCache.fetch(child, :foreground, cache)

    assert {:ok, %{relations: [relation], next_cursor: nil}} =
             TopologyAtlas.tile_relations(world, first.selection)

    assert relation.relation_id == "invented-link-a-b"
    assert [%{count: 1}] = first.flow_edges

    assert {:ok, mapping} = TopologyAtlas.new_ordinals(world, <<17::128>>)
    assert {:error, :not_ready} = WorldCache.install_ordinals(world, mapping, cache)
    assert {:ok, _info} = TopologyAtlas.apply_ordinals(world, mapping, [{"invented-device-a", 4_000_000_001}])
    assert {:ok, _info} = TopologyAtlas.seal_ordinals(world, mapping)
    assert :ok = WorldCache.install_ordinals(world, mapping, cache)

    assert {:ok, %{ordinals: %{info: %{mapped: 1, total: 2, assignment: installed_assignment}, mapping: installed}}} =
             WorldCache.world(cache)

    assignment =
      fn ->
        assert {:ok, again} = TopologyAtlas.new_ordinals(world, <<17::128>>)
        assert {:ok, _} = TopologyAtlas.apply_ordinals(world, again, [{"invented-device-a", 4_000_000_001}])
        assert {:ok, %{assignment: assignment}} = TopologyAtlas.seal_ordinals(world, again)
        assert byte_size(assignment) == 32
        assert assignment == installed_assignment
        assert :ok = WorldCache.install_ordinals(world, again, cache, {4_000_000_001, 1})
        assert {:ok, %{ordinals: stable, dictionary_ordinal: {4_000_000_001, 1}}} = WorldCache.world(cache)
        assert stable.mapping == installed
        assignment
      end
      |> Task.async()
      |> Task.await()

    assert {:ok, changed} =
             await_ordinal(world, <<17::128>>, System.monotonic_time(:millisecond) + 1_000)

    assert {:ok, _} = TopologyAtlas.apply_ordinals(world, changed, [{"invented-device-a", 4_000_000_002}])
    assert {:ok, %{assignment: other}} = TopologyAtlas.seal_ordinals(world, changed)
    refute other == assignment
    assert :ok = WorldCache.install_ordinals(world, changed, cache, {4_000_000_002, 1})
    assert {:ok, %{ordinals: replaced}} = WorldCache.world(cache)
    refute replaced.mapping == installed
    assert {:ok, health} = TopologyAtlas.new_health(world, 1)
    assert {:ok, %{glyphs: health_rows}} = TopologyAtlas.tile_health(world, health, first.selection)
    assert Enum.map(first.glyphs, & &1.id) == Enum.map(health_rows, & &1.id)

    # A fresh native world has different resources but identical geometry. The
    # cache must reuse bytes/revision and attach a selector from the new world.
    next_world = world()
    assert :ok = WorldCache.install(next_world, %{manifest | generation: 2}, prepared(next_world, manifest), cache)
    assert {:ok, %{ordinals: nil}} = WorldCache.world(cache)
    assert {:ok, foreign} = TopologyAtlas.new_ordinals(world, <<19::128>>)
    assert {:ok, _} = TopologyAtlas.seal_ordinals(world, foreign)
    assert {:error, :source_changed} = WorldCache.install_ordinals(world, foreign, cache)
    assert {:ok, true} = TopologyAtlas.release_ordinals(foreign)
    assert {:ok, second} = WorldCache.fetch(child, :foreground, cache)
    assert second.payload == first.payload
    assert second.revision == first.revision
    assert second.generation == 2
    assert {:ok, attached} = TopologyAtlas.new_ordinals(next_world, <<18::128>>)
    assert {:ok, _} = TopologyAtlas.seal_ordinals(next_world, attached)
    assert :ok = WorldCache.install_ordinals(next_world, attached, cache)
    assert :ok = WorldCache.clear_ordinals(cache)
    assert {:ok, %{ordinals: nil}} = WorldCache.world(cache)

    assert {:ok, %{relations: [%{relation_id: "invented-link-a-b"}]}} =
             TopologyAtlas.tile_relations(next_world, second.selection)

    {:ok, empty_key} = TileKey.new(@version, 3, 7, 7)
    assert {:ok, empty} = WorldCache.fetch(empty_key, :foreground, cache)
    assert <<"ARROW1", _rest::binary>> = empty.payload
    assert empty.flow_edges == []

    assert {:ok, %{relations: [], next_cursor: nil}} =
             TopologyAtlas.tile_relations(next_world, empty.selection)
  end

  test "external layer tiles include external glyphs and edges while keeping default internal tiles isolated" do
    cache = start_named_cache()
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)

    :ok =
      TopologyAtlas.add_positions(builder, [
        position("invented-device-a", 300_000),
        position("invented-device-b", 600_000),
        %{
          device_id: "asn:64512",
          label: "Example Transit",
          x: 9_000_000,
          y: 9_000_000,
          min_zoom: 0,
          parent_id: nil,
          component_id: "ext:0",
          component_z: 1,
          component_x: 1,
          component_y: 1,
          placement_depth: 4,
          active: true
        }
      ])

    :ok =
      TopologyAtlas.add_relations(builder, [
        %{relation_id: "invented-link-a-b", source_id: "invented-device-a", target_id: "invented-device-b"},
        %{
          relation_id: "ext:EGRESSES_TO:invented-device-b->asn:64512",
          source_id: "invented-device-b",
          target_id: "asn:64512",
          kind: "EGRESSES_TO",
          evidence_class: "external-egress"
        }
      ])

    {:ok, world} = TopologyAtlas.finish_world(builder)
    manifest = %{layout_version: @version, generation: 1, zmax: 16}
    assert :ok = WorldCache.install(world, manifest, prepared(world, manifest), cache)

    {:ok, base_key} = TileKey.parse(%{"layout_version" => @version, "z" => "0", "x" => "0", "y" => "0"})

    {:ok, ext_key} =
      TileKey.parse(%{"layout_version" => @version, "z" => "0", "x" => "0", "y" => "0", "layers" => "external"})

    assert base_key.external == false
    assert ext_key.external == true

    assert {:error, :invalid_tile} =
             TileKey.parse(%{"layout_version" => @version, "z" => "0", "x" => "0", "y" => "0", "layers" => "bogus"})

    assert {:ok, base_tile} = WorldCache.fetch(base_key, :foreground, cache)
    assert {:ok, ext_tile} = WorldCache.fetch(ext_key, :foreground, cache)
    refute base_tile.revision == ext_tile.revision
    assert length(base_tile.flow_edges) == 1
    assert length(ext_tile.flow_edges) == 2

    assert {:ok, health} = TopologyAtlas.new_health(world, 1)
    assert {:ok, %{glyphs: ext_health}} = TopologyAtlas.tile_health(world, health, ext_tile.selection)
    assert length(ext_health) == length(ext_tile.glyphs)
  end

  test "a neighborhood cannot claim a port shared beyond this page, or use a stale binding" do
    cache = start_named_cache()
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)
    ids = ~w(invented-juniper invented-fern invented-alder invented-birch)
    positions = ids |> Enum.with_index(1) |> Enum.map(fn {id, n} -> position(id, n * 220_000) end)
    assert :ok = TopologyAtlas.add_positions(builder, positions)

    relations =
      for {target, port, stale} <- [
            {"invented-fern", 7, false},
            {"invented-alder", 7, false},
            {"invented-birch", 8, true}
          ] do
        %{
          relation_id: "port-" <> target,
          source_id: "invented-juniper",
          target_id: target,
          kind: "CANONICAL_TOPOLOGY",
          evidence_class: "direct-physical",
          telemetry_eligible: true,
          source_if_index: port,
          stale: stale
        }
      end

    assert :ok = TopologyAtlas.add_relations(builder, relations)
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    manifest = %{layout_version: @version, generation: 1, zmax: 16}
    assert :ok = WorldCache.install(world, manifest, prepared(world, manifest), cache)
    tasks = start_supervised!(Supervisor.child_spec({Task.Supervisor, max_children: 4}, id: :overlay_tasks))

    overlay_opts = [cache: cache, health: nil, task_supervisor: tasks, pubsub: __MODULE__.NamedPubSub]
    overlay = start_supervised!({WorldOverlay, overlay_opts})

    for focus <- ~w(invented-fern invented-birch) do
      assert {:ok, %{relations: [edge]}} = TopologyAtlas.detail(world, {:neighborhood, focus})
      assert edge.traffic.rendered_edge_id == "port-" <> focus
      assert edge.traffic.source_id == "invented-juniper"
      assert edge.traffic.target_id == focus

      if focus == "invented-fern" do
        refute edge.stale
        assert edge.traffic.source_interface_degree == 2
      else
        assert edge.stale
      end

      params = %{"layout_version" => @version, "kind" => "neighborhood", "id" => focus, "generation" => "1"}
      assert {:ok, request} = WorldDetails.traffic_request(params)
      assert {:ok, level, [^edge]} = WorldDetails.traffic_page(request, cache)
      revision = WorldDetails.traffic_revision(level)
      assert {:ok, receipt} = WorldOverlayReader.prepare_scene(level, [edge], revision)
      refute hd(receipt.page.relations).telemetry_eligible and edge.stale
      settings = %{window_seconds: 900, freshness_seconds: 120, timeout_ms: 5_000}
      assert WorldFlow.request(receipt.page.relations, ~U[2001-04-05 06:07:08Z], settings).pairs == []
      assert {:ok, %{json: body}} = WorldOverlay.fetch_scene(params, revision, overlay)

      assert %{"rates" => [[nil, nil, nil, nil]], "fresh_until" => [[nil, nil, nil, nil]], "revision" => ^revision} =
               Jason.decode!(body)

      refute body =~ "interface"
      refute body =~ "invented-juniper"
      assert {:ok, %{json: ^body}} = WorldOverlay.fetch_scene(params, revision, overlay)
      assert {:error, :stale_revision} = WorldOverlay.fetch_scene(%{params | "id" => "invented-alder"}, revision, overlay)
      assert {:error, :stale_revision} = WorldOverlay.fetch_scene(%{params | "generation" => "2"}, revision, overlay)
    end
  end

  test "retained stale links preserve tile health and live traffic without attributing stale traffic" do
    cache = start_named_cache()
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)
    ids = Enum.map(1..4, &"invented-flow-#{&1}")
    positions = ids |> Enum.with_index(1) |> Enum.map(fn {id, n} -> position(id, n * 200_000) end)
    assert :ok = TopologyAtlas.add_positions(builder, positions)

    relations =
      for {source, target, stale} <- [
            {"invented-flow-1", "invented-flow-2", false},
            {"invented-flow-3", "invented-flow-4", true}
          ] do
        %{
          relation_id: source <> "-link",
          source_id: source,
          target_id: target,
          kind: "CANONICAL_TOPOLOGY",
          evidence_class: "direct-physical",
          telemetry_eligible: true,
          source_if_index: 1,
          target_if_index: 2,
          stale: stale
        }
      end

    assert :ok = TopologyAtlas.add_relations(builder, relations)
    assert {:ok, world} = TopologyAtlas.finish_world(builder)
    manifest = %{layout_version: @version, generation: 1, zmax: 16}
    assert :ok = WorldCache.install(world, manifest, prepared(world, manifest), cache)
    assert {:ok, health} = TopologyAtlas.new_health(world, 1)
    health_owner = __MODULE__.HealthReply
    progress = %{source_status: :seeding, reconciling: true, pending: 0, last_read_at: nil, reconciled_since: nil}

    start_supervised!(
      {Upstream,
       name: health_owner, reply: {:ok, %{world: world, health: health, manifest: manifest, progress: progress}}}
    )

    assert {:ok, key} = TileKey.new(@version, 3, 0, 0)
    assert {:ok, tile} = WorldCache.fetch(key, :foreground, cache)

    assert {:ok, overlay} =
             WorldOverlayReader.prepare(key, TileControl.fence(manifest), tile.revision, nil, cache, health_owner)

    assert Enum.sum(Enum.map(overlay.health.glyphs, & &1.counts.total)) == 4
    now = ~U[2001-04-05 06:07:08Z]
    settings = %{window_seconds: 900, freshness_seconds: 120, timeout_ms: 5_000}
    request = WorldFlow.request(overlay.page.relations, now, settings)
    assert Enum.sort(request.pairs) == [{"invented-flow-1", 1}, {"invented-flow-2", 2}]

    rows =
      for id <- ["invented-flow-1", "invented-flow-3"] do
        %{
          "device_id" => id,
          "if_index" => 1,
          "direction" => "out",
          "family" => "octets",
          "status" => "measured",
          "rate" => 64,
          "observed_at" => DateTime.shift(now, second: -10),
          "previous_observed_at" => DateTime.shift(now, second: -70)
        }
      end

    flow = WorldFlow.summarize(overlay.edges, overlay.page, rows, request)
    assert {:ok, native_tile} = TopologyAtlas.tile(world, key.z, key.x, key.y)
    assert Enum.map(flow.edges, & &1.id) == Enum.map(native_tile.edges, & &1.id)
    assert flow.coverage.rendered_relations == 2
    assert flow.coverage.selected_relations == 2

    for relation <- overlay.page.relations do
      edge = Enum.find(flow.edges, &(&1.id == relation.rendered_edge_id))

      if relation.source_id == "invented-flow-1" do
        assert edge.forward.animate
        assert edge.forward.octets_per_second == 64
      else
        refute edge.forward.animate
        refute edge.reverse.animate
        assert edge.forward.octets_per_second == nil
      end
    end

    # The real empty-tile path has no telemetry SQL. It still carries source
    # freshness and an empty row contract, encoded once into the cache payload.
    assert {:ok, empty_key} = TileKey.new(@version, 3, 7, 7)
    assert {:ok, empty} = WorldCache.fetch(empty_key, :foreground, cache)

    assert {:ok, prepared_empty} =
             WorldOverlayReader.prepare(empty_key, TileControl.fence(manifest), empty.revision, nil, cache, health_owner)

    assert {:ok, %{payload: %{binary: <<"SRTO", _rest::binary>>} = content}} =
             WorldOverlayReader.read_rates(prepared_empty, settings)

    assert content |> Map.keys() |> Enum.sort() == [:binary, :generation, :layout_version]
  end

  test "wire and selection budget overflow generalize without losing membership" do
    for bytes <- [160_000, 1_048_576] do
      id = "invented:" <> String.duplicate("x", bytes)
      assert {:ok, builder} = TopologyAtlas.new_builder(@version, 16)
      assert :ok = TopologyAtlas.add_positions(builder, [position(id, 100)])
      assert {:ok, world} = TopologyAtlas.finish_world(builder)
      assert {:ok, key} = TileKey.new(@version, 0, 0, 0)
      assert {:ok, tile} = WorldTile.build(world, key)
      assert byte_size(tile.payload) <= 262_144
      assert {:ok, health} = TopologyAtlas.new_health(world, 1)
      assert {:ok, %{glyphs: [glyph]}} = TopologyAtlas.tile_health(world, health, tile.selection)
      assert glyph.counts == %{total: 1, observed: 0, healthy: 0, unavailable: 0, unknown: 1}
      assert {:ok, selected} = TopologyAtlas.aggregate_selection(world, tile.selection, glyph.id)
      assert {:ok, %{member_count: 1}} = TopologyAtlas.aggregate_info(selected)
    end
  end

  defp start_named_cache do
    {:ok, _applications} = Application.ensure_all_started(:phoenix_pubsub)
    pubsub = __MODULE__.NamedPubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})
    tasks = start_supervised!({Task.Supervisor, max_children: 4})
    start_supervised!({WorldCache, name: WorldCache, task_supervisor: tasks, pubsub: pubsub})
  end

  defp prepared(world, manifest) do
    Map.new(TileKey.low_zoom(manifest), fn key ->
      {:ok, tile} = WorldTile.build(world, key)
      {key, tile}
    end)
  end

  defp world do
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)

    :ok =
      TopologyAtlas.add_positions(builder, [
        position("invented-device-a", 300_000),
        position("invented-device-b", 600_000)
      ])

    :ok =
      TopologyAtlas.add_relations(builder, [
        %{relation_id: "invented-link-a-b", source_id: "invented-device-a", target_id: "invented-device-b"}
      ])

    {:ok, world} = TopologyAtlas.finish_world(builder)
    world
  end

  defp await_ordinal(world, epoch, deadline) do
    case TopologyAtlas.new_ordinals(world, epoch) do
      {:error, :busy} = error ->
        if System.monotonic_time(:millisecond) < deadline do
          receive do
          after
            1 -> await_ordinal(world, epoch, deadline)
          end
        else
          error
        end

      result ->
        result
    end
  end

  defp position(id, coordinate) do
    %{
      device_id: id,
      label: "Synthetic device",
      x: coordinate,
      y: coordinate,
      min_zoom: 0,
      parent_id: nil,
      component_id: "invented-component",
      component_z: 1,
      component_x: 0,
      component_y: 0,
      placement_depth: 4,
      active: true
    }
  end
end

defmodule ServiceRadarWebNG.Topology.WorldTileTest.Upstream do
  @moduledoc false
  use GenServer

  def start_link(opts) do
    GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :reply), name: Keyword.fetch!(opts, :name))
  end

  @impl true
  def init(reply), do: {:ok, reply}

  @impl true
  def handle_call(_request, _from, reply), do: {:reply, reply, reply}
end
