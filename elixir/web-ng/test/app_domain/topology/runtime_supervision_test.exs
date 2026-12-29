defmodule ServiceRadarWebNG.Topology.RuntimeSupervisionTest do
  # Dashboard topology links and GodViewStream link edges call RuntimeGraph by
  # name, so the application supervision tree -- not a per-test manual start --
  # must keep it running.
  use ExUnit.Case, async: false

  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.RuntimeGraph
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldLoader
  alias ServiceRadarWebNG.Topology.WorldSupervisor

  @moduletag :web_ng_shared_fixture_db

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
    assert is_pid(Process.whereis(WorldCache))
    refute Process.whereis(WorldLoader)
    refute Process.whereis(BitmapIndex)
  end

  test "the default topology supervisor still starts workers after the cache" do
    app = :serviceradar_web_ng
    key = :topology_world_workers_enabled
    original = Application.fetch_env!(app, key)

    try do
      Application.delete_env(app, key)
      assert {:ok, {%{strategy: :rest_for_one}, children}} = WorldSupervisor.init([])
      assert [%{id: :tile_cache}, %{id: :world_dependents}] = children
    after
      Application.put_env(app, key, original)
    end
  end
end
