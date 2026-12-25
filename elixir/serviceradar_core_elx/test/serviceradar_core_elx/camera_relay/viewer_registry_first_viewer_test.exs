defmodule ServiceRadarCoreElx.CameraRelay.ViewerRegistryFirstViewerTest do
  @moduledoc """
  A relay that opened on this node and that no viewer joins. The timers are
  fired by the test, so the intervals are long enough never to fire themselves.
  """
  use ExUnit.Case, async: false

  alias ServiceRadar.Camera.RelayPubSub
  alias ServiceRadarCoreElx.CameraRelay.ViewerRegistry

  @idle_close_ms 1_000
  @first_viewer_ms 3_600_000

  defmodule CloserStub do
    @moduledoc false

    # RelaySessionManager answers an idle close with the session as it left it:
    # closing, or still active while another consumer holds a lease on it.
    def request_close(relay_session_id, opts) do
      send(opts[:test_pid], {:request_close, relay_session_id, self(), opts})
      {:ok, %{id: relay_session_id, status: opts[:status]}}
    end
  end

  defmodule TrackerStub do
    @moduledoc false

    def sync_viewer_count(_relay_session_id, _viewer_count, _attrs \\ %{}), do: :ok

    def mark_closing(relay_session_id, attrs) do
      send(
        Application.fetch_env!(:serviceradar_core_elx, :first_viewer_test_pid),
        {:mark_closing, relay_session_id, attrs}
      )

      :ok
    end

    def fetch_session(relay_session_id), do: %{relay_session_id: relay_session_id, status: "active"}
  end

  defmodule QuiescentTrackerStub do
    @moduledoc false

    def sync_viewer_count(_relay_session_id, _viewer_count, _attrs \\ %{}), do: :ok
    def mark_closing(_relay_session_id, _attrs), do: :ok
    def fetch_session(_relay_session_id), do: nil
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    if !Process.whereis(ServiceRadar.PubSub), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    if !Process.whereis(ViewerRegistry), do: start_supervised!(ViewerRegistry)
    :ok
  end

  setup do
    previous = :sys.get_state(ViewerRegistry)
    Application.put_env(:serviceradar_core_elx, :first_viewer_test_pid, self())
    use_closer(:closing)

    on_exit(fn ->
      drain_and_restore(previous)
      Application.delete_env(:serviceradar_core_elx, :first_viewer_test_pid)
    end)

    {:ok, relay: "relay-first-viewer-#{System.unique_integer([:positive])}"}
  end

  test "a relay no viewer joined is closed as idle", %{relay: relay} do
    :ok = ViewerRegistry.relay_started(relay)
    fire(relay)

    assert_receive {:request_close, ^relay, closer, opts}
    assert opts[:reason] == "viewer idle timeout"
    assert_receive {:mark_closing, ^relay, %{viewer_count: 0}}

    state = await_close(closer)
    assert state.closing == %{}
    refute MapSet.member?(state.unwatched, relay)
    refute Map.has_key?(state.close_timers, relay)
  end

  test "a relay a viewer joined before the first-viewer timer stays open", %{relay: relay} do
    :ok = ViewerRegistry.relay_started(relay)
    :ok = RelayPubSub.viewer_join(relay, "viewer-a")

    refute Map.has_key?(:sys.get_state(ViewerRegistry).close_timers, relay)
    # A timer message already on its way when the viewer joined.
    send(ViewerRegistry, {:idle_close_relay, relay})
    assert :sys.get_state(ViewerRegistry).closing == %{}
    assert ViewerRegistry.viewer_count(relay) == 1

    :ok = RelayPubSub.viewer_leave(relay, "viewer-a")
    assert Process.read_timer(timer(relay)) <= @idle_close_ms
  end

  test "a relay another consumer holds is kept, and asked again only after another first-viewer interval",
       %{relay: relay} do
    use_closer(:active)
    :ok = ViewerRegistry.relay_started(relay)
    fire(relay)

    assert_receive {:request_close, ^relay, closer, _opts}

    state = await_close(closer)
    assert state.closing == %{}
    assert MapSet.member?(state.unwatched, relay)
    assert Process.read_timer(timer(relay)) > @idle_close_ms
    refute_received {:mark_closing, ^relay, _attrs}
  end

  test "a page that joins a relay after its opener's viewer left keeps its picture", %{relay: relay} do
    :ok = ViewerRegistry.relay_started(relay)
    :ok = RelayPubSub.viewer_join(relay, "viewer-opener")
    :ok = RelayPubSub.viewer_leave(relay, "viewer-opener")
    :ok = RelayPubSub.viewer_join(relay, "viewer-second")

    refute Map.has_key?(:sys.get_state(ViewerRegistry).close_timers, relay)
    send(ViewerRegistry, {:idle_close_relay, relay})
    assert :sys.get_state(ViewerRegistry).closing == %{}
    assert ViewerRegistry.viewer_count(relay) == 1

    :ok = RelayPubSub.viewer_leave(relay, "viewer-second")
  end

  defp use_closer(status) do
    test_pid = self()

    :sys.replace_state(ViewerRegistry, fn state ->
      reset_viewers_table(%{})

      Map.merge(state, %{
        viewers: %{},
        close_timers: %{},
        unwatched: MapSet.new(),
        idle_close_ms: @idle_close_ms,
        first_viewer_ms: @first_viewer_ms,
        session_closer: CloserStub,
        session_closer_opts: [test_pid: test_pid, status: status],
        session_tracker: TrackerStub
      })
    end)
  end

  defp timer(relay), do: Map.fetch!(:sys.get_state(ViewerRegistry).close_timers, relay)

  # Waits until the registry has taken the close task's answer.
  defp await_close(closer) do
    ref = Process.monitor(closer)
    assert_receive {:DOWN, ^ref, :process, ^closer, _reason}
    :sys.get_state(ViewerRegistry)
  end

  # Fires the relay's pending timer now.
  defp fire(relay) do
    ref = timer(relay)
    assert Process.read_timer(ref) > @idle_close_ms
    Process.cancel_timer(ref)
    send(ViewerRegistry, {:idle_close_relay, relay})
  end

  defp drain_and_restore(previous) do
    :sys.replace_state(ViewerRegistry, fn state ->
      state
      |> cancel_close_timers()
      |> Map.put(:idle_close_ms, previous.idle_close_ms)
      |> Map.put(:session_tracker, QuiescentTrackerStub)
    end)

    await_closing_tasks()

    :sys.replace_state(ViewerRegistry, fn state ->
      _ = cancel_close_timers(state)
      reset_viewers_table(previous.viewers)
      previous
    end)
  end

  defp reset_viewers_table(viewers) do
    true = :ets.delete_all_objects(:camera_relay_viewers)
    true = :ets.insert(:camera_relay_viewers, Enum.to_list(viewers))
  end

  defp await_closing_tasks(deadline \\ System.monotonic_time(:millisecond) + 1_000) do
    case :sys.get_state(ViewerRegistry).closing do
      closing when map_size(closing) == 0 ->
        :ok

      closing ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          raise "ViewerRegistry still has in-flight closing tasks during teardown: #{inspect(closing)}"
        end

        wait_for_closing_task(remaining)
        await_closing_tasks(deadline)
    end
  end

  defp wait_for_closing_task(remaining) do
    case Task.Supervisor.children(ServiceRadarCoreElx.CameraRelay.ViewerRegistry.TaskSupervisor) do
      [pid | _] -> await_process_down(pid, remaining)
      [] -> Process.sleep(1)
    end
  end

  defp await_process_down(pid, remaining) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      remaining -> Process.demonitor(ref, [:flush])
    end
  end

  defp cancel_close_timers(state) do
    Enum.each(Map.values(Map.get(state, :close_timers, %{})), &Process.cancel_timer/1)
    Map.put(state, :close_timers, %{})
  end
end
