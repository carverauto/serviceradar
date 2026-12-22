defmodule ServiceRadarCoreElx.CameraMediaSession.Persistence do
  @moduledoc """
  The database side of one relay session, kept off that session's process.

  Renewals and viewer syncs run one at a time in a task, so they reach the
  database in the order they were asked for while media keeps flowing. What
  waits behind the running one is bounded: at most one renewal, one viewer
  sync, and one release per viewer that left in the meantime.

  Opening and closing are waited for. Both are the relay's own lifecycle and
  hold up nobody else's.
  """

  alias ServiceRadar.Camera.RelaySessionLifecycle

  @task_supervisor ServiceRadarCoreElx.CameraMediaSession.TaskSupervisor
  @close_settle_ms 1_000

  @enforce_keys [:module, :opts, :relay_session_id, :media_ingest_id]
  defstruct [
    :module,
    :opts,
    :relay_session_id,
    :media_ingest_id,
    :running,
    renew: nil,
    viewers: nil,
    released: %{}
  ]

  def new(relay_session_id, media_ingest_id) do
    %__MODULE__{
      module: Application.get_env(:serviceradar_core_elx, :camera_relay_session_lifecycle, RelaySessionLifecycle),
      opts: Application.get_env(:serviceradar_core_elx, :camera_relay_session_lifecycle_opts, []),
      relay_session_id: relay_session_id,
      media_ingest_id: media_ingest_id
    }
  end

  def activate(store, attrs), do: await(store, :activate_session, attrs)

  @doc "Queues a lease renewal. A renewal carries the viewers, so it replaces a waiting viewer sync."
  def renew(store, viewer_attrs) do
    run_next(%{store | renew: Map.put(viewer_attrs, :renew_ingest?, true), viewers: nil})
  end

  @doc "Queues the current viewers and, when one left, the release of its lease."
  def sync_viewers(store, viewer_attrs, nil) do
    run_next(%{store | viewers: Map.put(viewer_attrs, :renew_ingest?, false)})
  end

  def sync_viewers(store, viewer_attrs, released_viewer_id) do
    attrs = Map.merge(viewer_attrs, %{renew_ingest?: false, released_viewer_id: released_viewer_id})
    run_next(%{store | released: Map.put(store.released, released_viewer_id, attrs)})
  end

  @doc """
  Matches a message against the running task. Returns the finished operation
  and its result, or `:unrelated`.
  """
  def handle_message(%{running: {%Task{ref: ref}, operation}} = store, {ref, result}) do
    Process.demonitor(ref, [:flush])
    {operation, result, run_next(%{store | running: nil})}
  end

  def handle_message(%{running: {%Task{ref: ref}, operation}} = store, {:DOWN, ref, :process, _pid, reason}) do
    {operation, {:error, {:persistence_crashed, reason}}, run_next(%{store | running: nil})}
  end

  def handle_message(_store, _message), do: :unrelated

  @doc "Ends the relay in the database. Anything still waiting is superseded by the close."
  def close(store, attrs), do: store |> settle() |> await(:close_session, attrs)

  def fail(store, attrs), do: store |> settle() |> await(:fail_session, attrs)

  defp run_next(%{running: nil, renew: %{} = attrs} = store), do: start(%{store | renew: nil}, :renew, attrs)

  defp run_next(%{running: nil, released: released} = store) when map_size(released) > 0 do
    {viewer_id, attrs} = Enum.at(released, 0)
    start(%{store | released: Map.delete(released, viewer_id)}, :sync_viewers, attrs)
  end

  defp run_next(%{running: nil, viewers: %{} = attrs} = store) do
    start(%{store | viewers: nil}, :sync_viewers, attrs)
  end

  defp run_next(store), do: store

  defp start(store, operation, attrs), do: %{store | running: {async(store, :heartbeat_session, attrs), operation}}

  # The close must be the last write, so the running one gets a moment to
  # finish and is stopped (its transaction rolls back) if it does not.
  defp settle(%{running: nil} = store), do: %{store | renew: nil, viewers: nil, released: %{}}

  defp settle(%{running: {task, _operation}} = store) do
    _ = Task.yield(task, @close_settle_ms) || Task.shutdown(task, :brutal_kill)
    settle(%{store | running: nil})
  end

  defp await(store, function, attrs) do
    case store |> async(function, attrs) |> Task.yield(:infinity) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:persistence_crashed, reason}}
    end
  end

  defp async(%{module: module, opts: opts, relay_session_id: id, media_ingest_id: ingest_id}, function, attrs) do
    Task.Supervisor.async_nolink(@task_supervisor, fn -> apply(module, function, [id, ingest_id, attrs, opts]) end)
  end
end
