defmodule ServiceRadarCoreElx.CameraMediaSession.Persistence do
  @moduledoc """
  The database side of one relay session, kept off that session's process.

  Renewals and viewer syncs run one at a time in a task, so they reach the
  database in the order they were asked for while media keeps flowing. What
  waits behind the running one is bounded: the latest viewer snapshot, whether
  a renewal is due, and the ids of up to 64 viewers that left in the
  meantime. Every write carries the latest snapshot, so a departed viewer is
  never acquired again; past the bound the oldest id is dropped and its lease
  expires on its own.

  Opening and closing are waited for. Both are the relay's own lifecycle and
  hold up nobody else's.
  """

  alias ServiceRadar.Camera.RelaySessionLifecycle

  @task_supervisor ServiceRadarCoreElx.CameraMediaSession.TaskSupervisor
  @close_settle_ms 1_000
  @max_released 64

  @enforce_keys [:module, :opts, :relay_session_id, :media_ingest_id]
  defstruct [
    :module,
    :opts,
    :relay_session_id,
    :media_ingest_id,
    :running,
    viewers: nil,
    renew?: false,
    released: []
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

  @doc "Queues a lease renewal, which also writes the viewers."
  def renew(store, viewer_attrs), do: run_next(%{store | viewers: viewer_attrs, renew?: true})

  @doc "Queues the current viewers and, when one left, the release of its lease."
  def sync_viewers(store, viewer_attrs, nil), do: run_next(%{store | viewers: viewer_attrs})

  def sync_viewers(store, viewer_attrs, released_viewer_id) do
    released = Enum.take(List.delete(store.released, released_viewer_id) ++ [released_viewer_id], -@max_released)
    run_next(%{store | viewers: viewer_attrs, released: released})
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

  defp run_next(%{running: nil, viewers: %{} = viewers} = store) do
    {operation, attrs, store} = next_write(store, viewers)
    start(store, operation, attrs)
  end

  defp run_next(store), do: store

  defp next_write(%{renew?: true} = store, viewers) do
    {:renew, Map.put(viewers, :renew_ingest?, true), %{store | renew?: false, viewers: keep(viewers, store.released)}}
  end

  defp next_write(%{released: []} = store, viewers) do
    {:sync_viewers, Map.put(viewers, :renew_ingest?, false), %{store | viewers: nil}}
  end

  defp next_write(%{released: [viewer_id | rest]} = store, viewers) do
    attrs = Map.merge(viewers, %{renew_ingest?: false, released_viewer_id: viewer_id})
    {:sync_viewers, attrs, %{store | viewers: keep(viewers, rest), released: rest}}
  end

  # Releases still waiting are written with the latest snapshot.
  defp keep(_viewers, []), do: nil
  defp keep(viewers, _released), do: viewers

  defp start(store, operation, attrs), do: %{store | running: {async(store, :heartbeat_session, attrs), operation}}

  # The close must be the last write, so the running one gets a moment to
  # finish and is stopped (its transaction rolls back) if it does not.
  defp settle(%{running: nil} = store), do: %{store | viewers: nil, renew?: false, released: []}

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
