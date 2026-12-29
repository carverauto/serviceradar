defmodule ServiceRadarWebNG.Topology.WorldSupervisor do
  @moduledoc """
  Owns the per-web-node native world and bounded tile tasks.

  By default, the publication loader starts after the cache. Losing the
  cache restarts the loader so its remembered generation cannot
  prevent a cold rebuild. Losing only the loader retains the last good world.
  """

  use Supervisor

  alias ServiceRadarWebNG.Topology.BitmapIndex
  alias ServiceRadarWebNG.Topology.BitmapQueries
  alias ServiceRadarWebNG.Topology.WorldCache
  alias ServiceRadarWebNG.Topology.WorldHealth
  alias ServiceRadarWebNG.Topology.WorldLoader
  alias ServiceRadarWebNG.Topology.WorldOverlay

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    tile_tasks = ServiceRadarWebNG.Topology.TileTasks
    load_tasks = ServiceRadarWebNG.Topology.WorldLoadTasks
    watch_tasks = ServiceRadarWebNG.Topology.TileWatchTasks
    health_tasks = ServiceRadarWebNG.Topology.WorldHealthTasks
    detail_tasks = ServiceRadarWebNG.Topology.WorldDetailTasks
    detail_guards = ServiceRadarWebNG.Topology.WorldDetailGuards
    overlay_tasks = ServiceRadarWebNG.Topology.WorldOverlayTasks
    bitmap_tasks = ServiceRadarWebNG.Topology.BitmapIndexTasks

    bitmap_children = [
      Supervisor.child_spec({Task.Supervisor, name: bitmap_tasks, max_children: 1}, id: bitmap_tasks),
      {BitmapIndex, name: BitmapIndex, task_supervisor: bitmap_tasks, pubsub: ServiceRadar.PubSub},
      {BitmapQueries, []}
    ]

    # Each owner and its task supervisors share a restart boundary. Otherwise
    # an owner crash loses its timeout while an orphan still occupies the pool.
    cache_children = [
      Supervisor.child_spec({Task.Supervisor, name: tile_tasks, max_children: 4}, id: tile_tasks),
      Supervisor.child_spec({Task.Supervisor, name: watch_tasks, max_children: 64}, id: watch_tasks),
      Supervisor.child_spec({Task.Supervisor, name: detail_tasks, max_children: 16}, id: detail_tasks),
      Supervisor.child_spec({Task.Supervisor, name: detail_guards, max_children: 16}, id: detail_guards),
      {WorldCache, task_supervisor: tile_tasks, pubsub: ServiceRadar.PubSub}
    ]

    loader_children = [
      Supervisor.child_spec({Task.Supervisor, name: load_tasks, max_children: 1}, id: load_tasks),
      {WorldLoader, name: WorldLoader, cache: WorldCache, task_supervisor: load_tasks, pubsub: ServiceRadar.PubSub}
    ]

    health_children = [
      Supervisor.child_spec({Task.Supervisor, name: health_tasks, max_children: 1}, id: health_tasks),
      {WorldHealth, name: WorldHealth, cache: WorldCache, task_supervisor: health_tasks, pubsub: ServiceRadar.PubSub}
    ]

    overlay_children = [
      Supervisor.child_spec({Task.Supervisor, name: overlay_tasks, max_children: 4}, id: overlay_tasks),
      {WorldOverlay,
       name: WorldOverlay,
       cache: WorldCache,
       health: WorldHealth,
       task_supervisor: overlay_tasks,
       pubsub: ServiceRadar.PubSub}
    ]

    # Both depend on the cache, but a loader retry/restart must retain health.
    dependents = %{
      id: :world_dependents,
      start:
        {Supervisor, :start_link,
         [
           [
             group(:world_loader, loader_children),
             group(:world_health, health_children),
             group(:world_overlay, overlay_children),
             group(:bitmap_index, bitmap_children)
           ],
           [strategy: :one_for_one]
         ]},
      type: :supervisor
    }

    cache = group(:tile_cache, cache_children)

    children =
      if Application.get_env(:serviceradar_web_ng, :topology_world_workers_enabled, true) do
        [cache, dependents]
      else
        [cache]
      end

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp group(id, children) do
    %{
      id: id,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_all]]},
      type: :supervisor
    }
  end
end
