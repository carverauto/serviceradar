defmodule ServiceRadarWebNG.Topology.RuntimeSupervisionTest do
  # Dashboard topology links and GodViewStream link edges call RuntimeGraph by
  # name, so the application supervision tree -- not a per-test manual start --
  # must keep it running.
  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.BitmapIndexTasks
  alias ServiceRadarWebNG.Topology.BitmapQueries
  alias ServiceRadarWebNG.Topology.RuntimeGraph
  alias ServiceRadarWebNG.Topology.TileTasks
  alias ServiceRadarWebNG.Topology.TileWatchTasks
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldDetailGuards
  alias ServiceRadarWebNG.Topology.WorldDetailTasks
  alias ServiceRadarWebNG.Topology.WorldHealth
  alias ServiceRadarWebNG.Topology.WorldHealthTasks
  alias ServiceRadarWebNG.Topology.WorldLoader
  alias ServiceRadarWebNG.Topology.WorldLoadTasks
  alias ServiceRadarWebNG.Topology.WorldOverlay
  alias ServiceRadarWebNG.Topology.WorldOverlayTasks
  alias ServiceRadarWebNG.Topology.WorldSupervisor

  @moduletag :web_ng_shared_fixture_db

  @cache_task_supervisors [
    TileTasks,
    TileWatchTasks,
    WorldDetailTasks,
    WorldDetailGuards
  ]

  @dependent_processes [
    WorldLoadTasks,
    WorldLoader,
    WorldHealthTasks,
    WorldHealth,
    WorldOverlayTasks,
    WorldOverlay,
    BitmapIndexTasks,
    BitmapIndex,
    BitmapQueries
  ]

  test "application supervision runs the runtime topology graph" do
    child_ids =
      for {id, _pid, _type, _modules} <- Supervisor.which_children(ServiceRadarWebNG.Supervisor) do
        id
      end

    assert RuntimeGraph in child_ids
    assert is_pid(Process.whereis(RuntimeGraph))
    assert {:ok, links} = RuntimeGraph.get_links()
    assert is_list(links)
  end

  test "the shared tile cache has no competing database readers in sandbox tests" do
    assert [{:tile_cache, tile_cache_pid, :supervisor, _modules}] =
             Supervisor.which_children(WorldSupervisor)

    assert is_pid(tile_cache_pid)

    cache_children =
      for {id, pid, type, _modules} <- Supervisor.which_children(tile_cache_pid), into: %{} do
        {id, {pid, type}}
      end

    assert cache_children |> Map.keys() |> Enum.sort() ==
             Enum.sort([WorldCache | @cache_task_supervisors])

    for task_supervisor <- @cache_task_supervisors do
      assert {pid, :supervisor} = cache_children[task_supervisor]
      assert is_pid(pid)
      assert Process.whereis(task_supervisor) == pid
    end

    assert {cache_pid, :worker} = cache_children[WorldCache]
    assert is_pid(cache_pid)
    assert Process.whereis(WorldCache) == cache_pid

    for process_name <- @dependent_processes do
      refute Process.whereis(process_name)
    end
  end

  @tag :db_free
  test "the default topology supervisor still starts workers after the cache" do
    app = :serviceradar_web_ng
    key = :topology_world_workers_enabled
    original = Application.fetch_env!(app, key)
    assert original == false

    try do
      Application.delete_env(app, key)
      assert {:ok, {%{strategy: :rest_for_one}, children}} = WorldSupervisor.init([])

      assert Enum.map(children, &supervision_tree/1) == [
               {:tile_cache, :one_for_all,
                [
                  {TileTasks, Task.Supervisor},
                  {TileWatchTasks, Task.Supervisor},
                  {WorldDetailTasks, Task.Supervisor},
                  {WorldDetailGuards, Task.Supervisor},
                  {WorldCache, WorldCache}
                ]},
               {:world_dependents, :one_for_one,
                [
                  {:world_loader, :one_for_all, [{WorldLoadTasks, Task.Supervisor}, {WorldLoader, WorldLoader}]},
                  {:world_health, :one_for_all, [{WorldHealthTasks, Task.Supervisor}, {WorldHealth, WorldHealth}]},
                  {:world_overlay, :one_for_all, [{WorldOverlayTasks, Task.Supervisor}, {WorldOverlay, WorldOverlay}]},
                  {:bitmap_index, :one_for_all,
                   [
                     {BitmapIndexTasks, Task.Supervisor},
                     {BitmapIndex, BitmapIndex},
                     {BitmapQueries, BitmapQueries}
                   ]}
                ]}
             ]
    after
      Application.put_env(app, key, original)
    end
  end

  defp supervision_tree(%{id: id, type: :supervisor, start: {Supervisor, :start_link, [children, opts]}}) do
    {id, Keyword.fetch!(opts, :strategy), Enum.map(children, &supervision_tree/1)}
  end

  defp supervision_tree(child_spec) do
    %{id: id, start: {mod, :start_link, _args}} = Supervisor.child_spec(child_spec, [])
    {id, mod}
  end
end
