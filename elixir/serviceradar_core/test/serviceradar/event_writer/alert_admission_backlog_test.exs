defmodule ServiceRadar.EventWriter.AlertAdmissionBacklogTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.EventWriter.AlertAdmissionBacklog
  alias ServiceRadar.Infrastructure.HealthTracker
  alias ServiceRadar.Observability.StatefulAlertEngine
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.ScriptedStatefulAlertEngine

  @moduletag :integration

  defmodule SlowEventEngine do
    @moduledoc false

    def evaluate_events(_events) do
      Process.sleep(100)
      :ok
    end

    def evaluate_metrics(_rows), do: :ok
  end

  defmodule LaneHoldingEngine do
    @moduledoc false
    # Its first call holds the caller -- a drainer, inside the lane lock -- until the test
    # releases it. Every call refuses for capacity, so the backlog stays where it is.
    def evaluate_events(_events) do
      if !Application.get_env(:serviceradar_core, :lane_holding_engine_released, false) do
        Application.put_env(:serviceradar_core, :lane_holding_engine_released, true)

        send(
          Application.fetch_env!(:serviceradar_core, :lane_holding_engine_test_pid),
          {:holding_lane, self()}
        )

        receive do
          :release -> :ok
        after
          10_000 -> :ok
        end
      end

      {:error, {:overloaded, :rule_bytes}}
    end

    def evaluate_metrics(_rows), do: {:error, {:overloaded, :rule_bytes}}
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  for signal <- [:event, :metric] do
    test "#{signal} records arriving behind a #{signal} backlog are admitted after it, in order" do
      signal = unquote(signal)
      ScriptedStatefulAlertEngine.use_in_test([{:error, {:overloaded, :rule_bytes}}])
      [first, second, third] = for n <- 1..3, do: record(signal, n)

      assert :ok = AlertAdmissionBacklog.admit(signal, [first, second])
      assert_receive {:evaluated, [_first, _second]}
      assert pending_ids(signal) == ids([first, second])

      # The lane holds a backlog, so the next record joins behind it instead
      # of being admitted ahead, and its batch admits the head in seq order.
      assert :ok = AlertAdmissionBacklog.admit(signal, [third])
      assert_receive {:evaluated, admitted}
      assert ids(admitted) == ids([first, second, third])
      refute_receive {:evaluated, _records}, 50
      assert pending_ids(signal) == []
    end
  end

  for signal <- [:event, :metric] do
    test "a prepared node leaves the #{signal} backlog for an activated node" do
      signal = unquote(signal)
      ScriptedStatefulAlertEngine.use_in_test([{:error, {:overloaded, :rule_bytes}}])
      [first, second, third] = for n <- 1..3, do: record(signal, n)

      assert :ok = AlertAdmissionBacklog.admit(signal, [first, second])
      assert_receive {:evaluated, [_first, _second]}
      assert pending_ids(signal) == ids([first, second])

      use_real_engine_in_mode(:prepared)

      assert AlertAdmissionBacklog.drain() == 0
      assert pending_ids(signal) == ids([first, second])

      assert :ok = AlertAdmissionBacklog.admit(signal, [third])
      assert pending_ids(signal) == ids([first, second])

      ScriptedStatefulAlertEngine.use_in_test([])
      Application.put_env(:serviceradar_core, :alert_evaluation_mode, :active)

      assert AlertAdmissionBacklog.drain() == 2
      assert_receive {:evaluated, admitted}
      assert ids(admitted) == ids([first, second])
      assert pending_ids(signal) == []
    end
  end

  test "a draining node fails records arriving behind a backlog and records nothing" do
    ScriptedStatefulAlertEngine.use_in_test([{:error, {:overloaded, :rule_bytes}}])
    [first, second] = for n <- 1..2, do: record(:event, n)
    parent = self()

    assert :ok = AlertAdmissionBacklog.admit(:event, [first])
    assert_receive {:evaluated, [_first]}
    assert pending_ids(:event) == ids([first])

    put_mode(:draining)

    assert {:error, :alert_evaluation_draining} =
             AlertAdmissionBacklog.admit(:event, [second],
               record: fn ->
                 send(parent, :recorded)
                 :ok
               end
             )

    refute_received :recorded
    assert pending_ids(:event) == ids([first])
  end

  test "a busy event lane does not spend the metric lane's drain budget" do
    ScriptedStatefulAlertEngine.use_in_test([
      {:error, {:overloaded, :rule_bytes}},
      {:error, {:overloaded, :rule_bytes}}
    ])

    event = record(:event, 1)
    metric = record(:metric, 1)

    assert :ok = AlertAdmissionBacklog.admit(:event, [event])
    assert :ok = AlertAdmissionBacklog.admit(:metric, [metric])
    assert pending_ids(:event) == ids([event])
    assert pending_ids(:metric) == ids([metric])

    Application.put_env(:serviceradar_core, :stateful_alert_engine, SlowEventEngine)

    assert AlertAdmissionBacklog.drain(budget_ms: 50) == 2
    assert pending_ids(:event) == []
    assert pending_ids(:metric) == []
  end

  @tag sandbox: :unboxed
  test "the scheduled drain retries a held event lane and deletes rows only once admitted" do
    records = for n <- 1..2, do: record(:event, n)
    on_exit(fn -> delete_pending(records) end)

    ScriptedStatefulAlertEngine.use_in_test([
      {:error, {:overloaded, :rule_bytes}},
      {:error, {:overloaded, :rule_bytes}}
    ])

    assert :ok = AlertAdmissionBacklog.admit(:event, records)
    assert_receive {:evaluated, _refused}

    owner = self()

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
            "alert-admission-backlog:lane:v1:event"
          ])

          send(owner, :event_lane_held)

          receive do
            :release_lane -> :ok
          after
            5_000 -> flunk("lane was never released")
          end
        end)
      end)

    assert_receive :event_lane_held, 5_000
    assert pending_among(records) == ids(records)
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:serviceradar, :event_writer, :alert_admission_backlog, :busy_retry],
        fn _name, _measurements, %{lane: "event"}, pid -> send(pid, :drain_saw_busy) end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    drain = Task.async(fn -> AlertAdmissionBacklog.drain(budget_ms: 3_000) end)
    assert_receive :drain_saw_busy, 5_000
    send(holder.pid, :release_lane)
    assert {:ok, :ok} = Task.await(holder)
    Task.await(drain)
    assert_receive {:evaluated, refused}
    assert ids(refused) == ids(records)
    assert pending_among(records) == ids(records)

    assert AlertAdmissionBacklog.drain() >= length(records)
    assert_receive {:evaluated, admitted}
    assert ids(admitted) == ids(records)
    assert pending_among(records) == []
  end

  # Readiness asks every connected peer and pauses to retry a refusal, while the lane lock
  # serializes the lane's admissions across the cluster. A batch therefore decides readiness
  # before it waits for the lane, never while holding it: what readiness says while the batch
  # waits behind another holder no longer reaches it.
  @tag sandbox: :unboxed
  test "a batch decides readiness before it waits for its lane" do
    [first, second] = records = for n <- 1..2, do: record(:event, n)
    on_exit(fn -> delete_pending(records) end)
    parent = self()

    ScriptedStatefulAlertEngine.use_in_test([{:error, {:overloaded, :rule_bytes}}])
    assert :ok = AlertAdmissionBacklog.admit(:event, [first])
    assert pending_among(records) == ids([first])

    Application.put_env(:serviceradar_core, :stateful_alert_engine, LaneHoldingEngine)
    Application.put_env(:serviceradar_core, :lane_holding_engine_test_pid, parent)

    on_exit(fn ->
      Application.delete_env(:serviceradar_core, :lane_holding_engine_test_pid)
      Application.delete_env(:serviceradar_core, :lane_holding_engine_released)
    end)

    drainer = Task.async(fn -> AlertAdmissionBacklog.admit_head(:event) end)
    assert_receive {:holding_lane, engine}, 5_000

    joining = Task.async(fn -> AlertAdmissionBacklog.admit(:event, [second]) end)
    assert eventually_waiting_for_lock?(), "the joining batch never waited for the lane lock"

    put_mode(:draining)
    send(engine, :release)

    assert {:refused, {:overloaded, :rule_bytes}} = Task.await(drainer, 5_000)
    assert :ok = Task.await(joining, 5_000)
    assert pending_among(records) == ids([first, second])
  end

  test "a genuine refusal fails the admission and defers nothing" do
    ScriptedStatefulAlertEngine.use_in_test([{:error, :alert_evaluation_draining}])
    event = record(:event, 1)

    assert {:error, :alert_evaluation_draining} = AlertAdmissionBacklog.admit(:event, [event])
    assert_receive {:evaluated, [_event]}
    assert pending_ids(:event) == []
  end

  test "the report publishes the backlog and is unhealthy once its head has waited too long" do
    ScriptedStatefulAlertEngine.use_in_test([{:error, :alert_evaluation_peer_not_ready}])
    parent = self()
    handler = "alert-admission-backlog-report-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:serviceradar, :event_writer, :alert_admission_backlog],
      fn _event, measurements, metadata, _config ->
        send(parent, {:backlog, metadata.lane, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert :ok = AlertAdmissionBacklog.report()
    assert_receive {:backlog, "event", %{pending_count: baseline}}
    assert {:ok, %{new_state: :healthy}} = current_health()

    assert :ok = AlertAdmissionBacklog.admit(:event, [record(:event, 1)])

    Repo.query!(
      "UPDATE platform.lifecycle_pending_admissions SET inserted_at = now() - interval '11 minutes' " <>
        "WHERE lane = 'event'"
    )

    assert :ok = AlertAdmissionBacklog.report()
    assert_receive {:backlog, "event", %{pending_count: pending, oldest_pending_ms: oldest}}
    assert pending == baseline + 1
    assert oldest >= 600_000
    assert {:ok, %{new_state: :unhealthy}} = current_health()
  end

  defp record(:event, n) do
    %{
      id: Ash.UUID.generate(),
      time: DateTime.shift(~U[2026-11-05 12:00:00.000000Z], second: n),
      class_uid: 2004,
      severity_id: 4,
      message: "synthetic backlog event #{n}"
    }
  end

  defp record(:metric, n) do
    %{
      id: Ash.UUID.generate(),
      timestamp: DateTime.shift(~U[2026-11-05 12:00:00.000000Z], second: n),
      gateway_id: "gateway-01",
      series_key: "synthetic:backlog:#{n}",
      metric_name: "synthetic_backlog_metric",
      value: n * 1.0
    }
  end

  defp use_real_engine_in_mode(mode) do
    Application.put_env(:serviceradar_core, :stateful_alert_engine, StatefulAlertEngine)
    put_mode(mode)
  end

  defp put_mode(mode) do
    previous = Application.fetch_env(:serviceradar_core, :alert_evaluation_mode)
    Application.put_env(:serviceradar_core, :alert_evaluation_mode, mode)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_core, :alert_evaluation_mode, value)
        :error -> Application.delete_env(:serviceradar_core, :alert_evaluation_mode)
      end
    end)
  end

  defp ids(records), do: Enum.map(records, &to_string(&1.id))

  defp pending_ids(signal) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT occurrence->>'id'
        FROM platform.lifecycle_pending_admissions
        WHERE lane = $1
        ORDER BY seq
        """,
        [Atom.to_string(signal)]
      )

    List.flatten(rows)
  end

  # Committed rows are shared with every other test on the database, so an unboxed case reads
  # and removes only its own.
  defp pending_among(records) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT occurrence->>'id'
        FROM platform.lifecycle_pending_admissions
        WHERE lane = 'event' AND occurrence->>'id' = ANY($1)
        ORDER BY seq
        """,
        [ids(records)]
      )

    List.flatten(rows)
  end

  defp delete_pending(records) do
    Repo.query!(
      "DELETE FROM platform.lifecycle_pending_admissions WHERE lane = 'event' AND occurrence->>'id' = ANY($1)",
      [ids(records)]
    )
  end

  # A session of this database waiting for an advisory lock: the joining batch, behind the
  # drainer that holds its lane.
  defp eventually_waiting_for_lock?(attempts \\ 100) do
    %{rows: [[waiting]]} =
      Repo.query!("""
      SELECT count(*) FROM pg_locks
      WHERE locktype = 'advisory' AND NOT granted
        AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
      """)

    cond do
      waiting > 0 ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually_waiting_for_lock?(attempts - 1)
    end
  end

  defp current_health, do: HealthTracker.current_status(:core, "alert-admission-backlog")
end
