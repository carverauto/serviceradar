defmodule ServiceRadar.Analytics.StarRocks.TraceWriteGateTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks.TraceWriteGate

  @moduletag :db_free

  setup do
    TraceWriteGate.resume_local()
    on_exit(fn -> TraceWriteGate.resume_local() end)
    :ok
  end

  describe "with_write/1" do
    test "runs load normally and tracks in_flight_local/0 across return and raise" do
      assert TraceWriteGate.in_flight_local() == 0
      refute TraceWriteGate.paused?()

      result =
        TraceWriteGate.with_write(fn ->
          assert TraceWriteGate.in_flight_local() == 1
          {:ok, :written}
        end)

      assert result == {:ok, :written}
      assert TraceWriteGate.in_flight_local() == 0

      assert_raise RuntimeError, "load boom", fn ->
        TraceWriteGate.with_write(fn ->
          assert TraceWriteGate.in_flight_local() == 1
          raise "load boom"
        end)
      end

      assert TraceWriteGate.in_flight_local() == 0
    end

    test "returns {:error, :trace_migration_paused} without running load while paused" do
      assert :ok = TraceWriteGate.pause_local(5_000)
      assert TraceWriteGate.paused?()

      parent = self()

      assert {:error, :trace_migration_paused} =
               TraceWriteGate.with_write(fn ->
                 send(parent, :unexpected_load)
                 {:ok, :written}
               end)

      refute_received :unexpected_load
      assert TraceWriteGate.in_flight_local() == 0

      assert :ok = TraceWriteGate.resume_local()
      refute TraceWriteGate.paused?()
      assert {:ok, :written} = TraceWriteGate.with_write(fn -> {:ok, :written} end)
    end

    # The pause is judged at exact instants rather than by sleeping past a
    # short deadline, so a slow runner cannot cross the deadline early.
    test "automatically unblocks writes once the bounded pause deadline expires" do
      started = System.monotonic_time(:millisecond)
      assert :ok = TraceWriteGate.pause_local(30, now_ms: started)

      assert TraceWriteGate.paused?(started + 29)
      refute TraceWriteGate.paused?(started + 30)

      # A pause that began a full bound ago has expired without resume_local/0.
      assert :ok = TraceWriteGate.pause_local(60_000)
      assert {:error, :trace_migration_paused} = TraceWriteGate.with_write(fn -> :ok end)

      assert :ok =
               TraceWriteGate.pause_local(30, now_ms: System.monotonic_time(:millisecond) - 30)

      refute TraceWriteGate.paused?()
      assert :ok = TraceWriteGate.with_write(fn -> :ok end)
    end
  end

  describe "cluster pause and drain" do
    test "drain_cluster/2 waits for in-flight loads to complete while rejecting new ones" do
      parent = self()

      writer =
        Task.async(fn ->
          TraceWriteGate.with_write(fn ->
            send(parent, :entered_load)

            receive do
              :finish_load -> {:ok, :done}
            end
          end)
        end)

      assert_receive :entered_load
      assert :ok = TraceWriteGate.pause_cluster(5_000, nodes: [node()])

      # New loads fail closed immediately while the earlier load is still in flight.
      assert {:error, :trace_migration_paused} = TraceWriteGate.with_write(fn -> :ok end)
      assert TraceWriteGate.in_flight_local() == 1

      drainer =
        Task.async(fn ->
          TraceWriteGate.drain_cluster(2_000, nodes: [node()], poll_ms: 10)
        end)

      Process.sleep(30)
      assert Task.yield(drainer, 0) == nil

      send(writer.pid, :finish_load)
      assert {:ok, :done} = Task.await(writer)
      assert :ok = Task.await(drainer)
      assert TraceWriteGate.in_flight_local() == 0
    end

    test "drain_cluster/2 returns {:error, :pause_bound_exceeded} when writes outlive budget" do
      parent = self()

      writer =
        Task.async(fn ->
          TraceWriteGate.with_write(fn ->
            send(parent, :entered_load)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :entered_load
      assert :ok = TraceWriteGate.pause_cluster(5_000, nodes: [node()])

      assert {:error, :pause_bound_exceeded} =
               TraceWriteGate.drain_cluster(40, nodes: [node()], poll_ms: 10)

      send(writer.pid, :release)
      assert :ok = Task.await(writer)
    end

    test "pause_cluster/2 fails closed and resumes all nodes when any node fails RPC" do
      parent = self()

      multicall = fn nodes, _mod, fun, _args, _timeout ->
        send(parent, {:multicall, fun, nodes})

        case fun do
          :pause_local -> [{:ok, :ok}, {:error, :noconnection}]
          :resume_local -> [{:ok, :ok}, {:ok, :ok}]
        end
      end

      assert {:error, {:trace_write_gate_pause_failed, [{:peer@host, {:error, :noconnection}}]}} =
               TraceWriteGate.pause_cluster(5_000,
                 nodes: [node(), :peer@host],
                 multicall: multicall
               )

      assert_received {:multicall, :pause_local, [_, :peer@host]}
      assert_received {:multicall, :resume_local, [_, :peer@host]}
    end
  end
end
