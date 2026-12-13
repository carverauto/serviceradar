defmodule ServiceRadarWebNG.Topology.WorldDetailsTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.TopologyAtlas
  alias ServiceRadarWebNG.Topology.TileKey
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldDetailGuards
  alias ServiceRadarWebNG.Topology.WorldDetails
  alias ServiceRadarWebNG.Topology.WorldDetailTasks
  alias ServiceRadarWebNG.Topology.WorldTile

  @moduletag :db_free
  @version "00000000-0000-4000-8000-000000000479"

  test "abandoning a detail request releases its blocked read worker" do
    tasks = WorldDetailTasks
    guards = WorldDetailGuards
    supervisor = start_supervised!({Task.Supervisor, name: tasks, max_children: 16})
    start_supervised!(Supervisor.child_spec({Task.Supervisor, name: guards, max_children: 16}, id: guards))
    cache = start_supervised!({WorldCache, task_supervisor: tasks, pubsub: ServiceRadar.PubSub})
    :ok = :sys.suspend(cache)
    :erlang.trace(supervisor, true, [:procs, {:tracer, self()}])

    params = %{
      "kind" => "device",
      "id" => "invented-router-a",
      "layout_version" => "00000000-0000-4000-8000-000000000477",
      "generation" => "1"
    }

    # A blocked real cache keeps the read alive without supplying a fabricated
    # world or receipt. Abandoning the caller must cancel this pending read.
    try do
      caller = spawn(fn -> WorldDetails.fetch(nil, params) end)
      assert_receive {:trace, ^supervisor, :spawn, worker, _mfa}
      ref = Process.monitor(worker)
      Process.exit(caller, :shutdown)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}, 1_000
    after
      :sys.resume(cache)
    end
  end

  test "traffic refreshes of evicted source tiles leave the last builder slot to interactive reads" do
    {:ok, _applications} = Application.ensure_all_started([:phoenix_pubsub, :telemetry])
    pubsub = __MODULE__.PubSub
    start_supervised!({Phoenix.PubSub, name: pubsub})

    for name <- [WorldDetailTasks, WorldDetailGuards] do
      start_supervised!(Supervisor.child_spec({Task.Supervisor, name: name, max_children: 4}, id: name))
    end

    builds = start_supervised!(Supervisor.child_spec({Task.Supervisor, max_children: 4}, id: :tile_builds))
    manifest = %{layout_version: @version, generation: 1, zmax: 16}
    world = aggregated_world()

    prepared =
      Map.new(TileKey.low_zoom(manifest), fn key ->
        {:ok, tile} = WorldTile.build(world, key)
        {key, tile}
      end)

    # One entry beyond the pinned low zooms: reading any other tile evicts the source.
    cache =
      start_supervised!({WorldCache, task_supervisor: builds, pubsub: pubsub, max_entries: map_size(prepared) + 1})

    assert :ok = WorldCache.install(world, manifest, prepared, cache)
    {:ok, source} = TileKey.new(@version, 3, 0, 0)
    {:ok, other} = TileKey.new(@version, 3, 7, 7)

    hazels = ["invented-hazel-a", "invented-hazel-b"]
    rowans = ["invented-rowan-a", "invented-rowan-b"]

    for {kind, column, members} <- [{"aggregate", 5, hazels}, {"bundle", 6, hazels ++ rowans}] do
      assert {:ok, tile} = WorldCache.fetch(source, :foreground, cache)

      id =
        case kind do
          "aggregate" -> Enum.find(tile.glyphs, &(to_string(&1.kind) == "aggregate")).id
          "bundle" -> hd(tile.flow_edges).id
        end

      assert {:ok, _tile} = WorldCache.fetch(other, :foreground, cache)

      params = %{
        "kind" => kind,
        "id" => id,
        "layout_version" => @version,
        "generation" => "1",
        "z" => "3",
        "x" => "0",
        "y" => "0",
        "tile_revision" => tile.revision
      }

      assert {:ok, request} = WorldDetails.traffic_request(%{params | "kind" => kind <> "_members"})
      release = occupy_builders(column, cache)

      assert {:error, :busy} = WorldDetails.traffic_page(request, cache)
      assert {:ok, %{content: %{id: ^id}}} = WorldDetails.fetch(nil, params)

      release.()
      assert {:ok, _tile} = WorldCache.fetch(other, :foreground, cache)
      assert {:ok, %{nodes: nodes}, _relations} = WorldDetails.traffic_page(request, cache)
      assert Enum.sort(Enum.map(nodes, & &1.id)) == members
    end
  end

  def hold_build(_event, _measurements, %{key: key}, {owner, held}) do
    if key in held do
      send(owner, {:building, self()})

      receive do
        :release -> :ok
      end
    end
  end

  # Holds three real builds, the whole background allowance, until released.
  defp occupy_builders(column, cache) do
    keys =
      for row <- 0..2 do
        {:ok, key} = TileKey.new(@version, 3, column, row)
        key
      end

    handler = {__MODULE__, column}
    event = [:serviceradar, :topology, :tile, :build, :start]
    :ok = :telemetry.attach(handler, event, &__MODULE__.hold_build/4, {self(), Enum.map(keys, &TileKey.id/1)})
    on_exit(fn -> :telemetry.detach(handler) end)
    reads = Enum.map(keys, &Task.async(fn -> WorldCache.fetch(&1, :foreground, cache) end))

    builders =
      for _key <- keys do
        assert_receive {:building, builder}, 1_000
        builder
      end

    fn ->
      Enum.each(builders, &send(&1, :release))
      assert Enum.all?(Task.await_many(reads), &match?({:ok, _tile}, &1))
    end
  end

  # Each pair shares one cluster cell at zoom 3, so its two links form one bundle.
  defp aggregated_world do
    {:ok, builder} = TopologyAtlas.new_builder(@version, 16)

    positions =
      for {id, coordinate} <- [
            {"invented-hazel-a", 300_000},
            {"invented-hazel-b", 300_500},
            {"invented-rowan-a", 1_600_000},
            {"invented-rowan-b", 1_600_500}
          ] do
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

    :ok = TopologyAtlas.add_positions(builder, positions)

    relations =
      for side <- ["a", "b"] do
        %{
          relation_id: "invented-trunk-" <> side,
          source_id: "invented-hazel-" <> side,
          target_id: "invented-rowan-" <> side
        }
      end

    :ok = TopologyAtlas.add_relations(builder, relations)

    {:ok, world} = TopologyAtlas.finish_world(builder)
    world
  end
end
