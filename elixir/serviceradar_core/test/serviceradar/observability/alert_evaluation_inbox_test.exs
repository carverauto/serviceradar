defmodule ServiceRadar.Observability.AlertEvaluationInboxTest do
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog
  import ServiceRadar.TestSupport.AlertInbox

  alias ServiceRadar.Observability.AlertEvaluationReceipt
  alias ServiceRadar.Observability.StatefulAlertEngine
  alias ServiceRadar.Observability.StatefulAlertEngine.Completion
  alias ServiceRadar.Observability.StatefulAlertEngine.EvaluationWorker
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Owner
  alias ServiceRadar.Observability.StatefulAlertEngine.RecoveryWorker
  alias ServiceRadar.Observability.StatefulAlertRuleState
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup {ServiceRadar.TestSupport.AlertInbox, :setup_inbox}

  @tag sandbox: :unboxed
  test "a failed wake-up insert preserves accepted work and a usable source transaction", %{
    rule: rule,
    actor: actor
  } do
    input = event()
    worker = Oban.Worker.to_string(EvaluationWorker)

    Repo.query!(
      "ALTER TABLE platform.oban_jobs ADD CONSTRAINT synthetic_alert_hint_fault " <>
        "CHECK (worker <> '#{worker}' OR args->>'rule_id' IS DISTINCT FROM '#{rule.id}')"
    )

    keys =
      try do
        assert {:ok, keys} =
                 Repo.transaction(fn ->
                   assert {:ok, keys} = Inbox.admit(:event, [input])
                   assert [_] = work(rule, actor)
                   assert %{rows: [[1]]} = Repo.query!("SELECT 1")

                   assert %{rows: [[0]]} =
                            Repo.query!(
                              "SELECT count(*) FROM platform.oban_jobs WHERE worker = $1 AND args->>'rule_id' = $2",
                              [worker, rule.id]
                            )

                   keys
                 end)

        keys
      after
        Repo.query!("ALTER TABLE platform.oban_jobs DROP CONSTRAINT synthetic_alert_hint_fault")
      end

    assert [_] = work(rule, actor)
    assert {:error, :evaluation_completion_timeout} = Completion.await(keys, 25)
    assert :ok = RecoveryWorker.perform(%Oban.Job{})
    assert %{failure: 0} = Oban.drain_queue(queue: :alerts, with_recursion: true)
    assert {:ok, [%{disposition: :completed}]} = Completion.await(keys, 1_000)
    assert [] = work(rule, actor)
    assert {:ok, ^keys} = Inbox.admit(:event, [input])
    assert [] = work(rule, actor)
    assert {:ok, :empty} = Owner.advance(rule.id)

    assert [%{bucket_counts: %{"1767225600" => 1}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  @tag sandbox: :unboxed
  test "recovery replaces discarded, missing and abandoned wake-ups without losing accepted input",
       %{
         rule: rule,
         actor: actor
       } do
    worker = Oban.Worker.to_string(EvaluationWorker)

    for loss <- [:discarded, :missing, :executing] do
      input = event()
      assert {:ok, keys} = Inbox.admit(:event, [input])

      assert [[hint_id]] =
               Repo.query!(
                 "SELECT id FROM platform.oban_jobs WHERE worker = $1 AND args->>'rule_id' = $2 AND state = 'available'",
                 [worker, rule.id]
               ).rows

      case loss do
        :discarded ->
          Repo.query!(
            "UPDATE platform.oban_jobs SET state = 'discarded', discarded_at = timezone('utc', now()) WHERE id = $1",
            [hint_id]
          )

        :missing ->
          Repo.query!("DELETE FROM platform.oban_jobs WHERE id = $1", [hint_id])

        :executing ->
          Repo.query!(
            "UPDATE platform.oban_jobs SET state = 'executing', attempt = 1, attempted_at = timezone('utc', now()) WHERE id = $1",
            [hint_id]
          )
      end

      assert [_] = work(rule, actor)
      assert {:error, :evaluation_completion_timeout} = Completion.await(keys, 25)
      assert :ok = RecoveryWorker.perform(%Oban.Job{})

      assert [[replacement_id]] =
               Repo.query!(
                 "SELECT id FROM platform.oban_jobs WHERE worker = $1 AND args->>'rule_id' = $2 AND state = 'available'",
                 [worker, rule.id]
               ).rows

      refute replacement_id == hint_id
      assert :ok = RecoveryWorker.perform(%Oban.Job{})

      assert [[replacement_id]] ==
               Repo.query!(
                 "SELECT id FROM platform.oban_jobs WHERE worker = $1 AND args->>'rule_id' = $2 AND state = 'available'",
                 [worker, rule.id]
               ).rows

      assert %{failure: 0} = Oban.drain_queue(queue: :alerts, with_recursion: true)
      assert {:ok, [%{disposition: :completed}]} = Completion.await(keys, 1_000)
      assert [] = work(rule, actor)
      assert {:ok, ^keys} = Inbox.admit(:event, [input])
      assert [] = work(rule, actor)
    end

    assert [%{bucket_counts: %{"1767225600" => 3}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  @tag sandbox: :unboxed
  test "a failed rule read rejects the batch and a repaired store accepts its redelivery", %{
    rule: rule,
    actor: actor
  } do
    input = event()

    Repo.query!(
      "ALTER TABLE platform.stateful_alert_rules RENAME COLUMN match TO synthetic_unavailable_match"
    )

    try do
      assert {:error, {:store_unavailable, _}} = StatefulAlertEngine.evaluate_events([input])
      assert [] = work(rule, actor)
    after
      Repo.query!(
        "ALTER TABLE platform.stateful_alert_rules RENAME COLUMN synthetic_unavailable_match TO match"
      )
    end

    assert :ok = StatefulAlertEngine.evaluate_events([input])
    assert [%{position: 1}] = work(rule, actor)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert [] = work(rule, actor)
  end

  @tag sandbox: :unboxed
  test "failed snapshot restoration backs off without overtaking and retries authoritative counts",
       %{
         rule: rule,
         actor: actor
       } do
    assert {:ok, [_]} = Inbox.admit(:event, [event()])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, keys} = Inbox.admit(:event, [event(), event()])

    Repo.query!(
      "ALTER TABLE platform.stateful_alert_rule_states RENAME TO synthetic_unavailable_alert_states"
    )

    try do
      assert {:snooze, 2} = EvaluationWorker.perform(%Oban.Job{args: %{"rule_id" => rule.id}})
      assert [%{position: 2, attempts: 1}, %{position: 3, attempts: 0}] = work(rule, actor)
      assert {:ok, {:backoff, seconds}} = Owner.advance(rule.id)
      assert seconds > 0
      assert {:error, :evaluation_completion_timeout} = Completion.await(keys, 25)
    after
      Repo.query!(
        "ALTER TABLE platform.synthetic_unavailable_alert_states RENAME TO stateful_alert_rule_states"
      )
    end

    Repo.query!(
      "UPDATE platform.alert_evaluation_work SET available_at = timezone('utc', now()) - interval '1 second' WHERE rule_id = $1 AND position = 2",
      [Ecto.UUID.dump!(rule.id)]
    )

    assert :ok = EvaluationWorker.perform(%Oban.Job{args: %{"rule_id" => rule.id}})

    assert {:ok, [%{disposition: :completed}, %{disposition: :completed}]} =
             Completion.await(keys, 1_000)

    assert [] = work(rule, actor)

    assert [%{bucket_counts: %{"1767225600" => 3}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)
  end

  @tag sandbox: :unboxed
  test "completion reports its deadline when a receipt read is blocked", %{
    rule: rule,
    actor: actor
  } do
    assert {:ok, keys} = Inbox.admit(:event, [event()])
    parent = self()

    {locker, monitor} =
      spawn_monitor(fn ->
        Repo.transaction(fn ->
          Repo.query!("LOCK TABLE platform.alert_evaluation_receipts IN ACCESS EXCLUSIVE MODE")
          send(parent, {:receipts_locked, self()})

          receive do
            :release -> :ok
          after
            15_000 -> raise "synthetic receipt lock was not released"
          end
        end)
      end)

    on_exit(fn -> if Process.alive?(locker), do: Process.exit(locker, :kill) end)
    assert_receive {:receipts_locked, ^locker}, 5_000

    try do
      # PostgreSQL, not the client, must enforce the expired budget: the
      # caller keeps the same live connection rather than a replacement.
      ensure_metric_publisher!()
      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
      assert {:error, :evaluation_completion_timeout} = Completion.await(keys, 25)
      assert %{rows: [[^backend]]} = Repo.query!("SELECT pg_backend_pid()")

      before_store_failures = alert_maintenance_store_failures()

      prune_log =
        capture_log([level: :warning], fn ->
          assert {:error, _} = AlertEvaluationReceipt.prune()
        end)

      assert alert_maintenance_store_failures() == before_store_failures + 1

      assert length(
               String.split(
                 prune_log,
                 "Could not prune expired alert evaluation receipts ({ServiceRadar.Observability.AlertEvaluationReceipt, :prune})"
               )
             ) == 2

      assert %{rows: [[^backend]]} = Repo.query!("SELECT pg_backend_pid()")
    after
      send(locker, :release)
      assert_receive {:DOWN, ^monitor, :process, ^locker, :normal}, 5_000
    end

    assert [%{position: 1}] = work(rule, actor)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, [%{disposition: :completed}]} = Completion.await(keys, 1_000)
    assert [] = work(rule, actor)
  end

  @tag sandbox: :unboxed
  test "multi-statement inbox transactions keep their connection when each statement is within budget" do
    %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")

    # Together the statements take 4.8 s, past a client deadline of the budget plus
    # one second; each alone has 1.8 s of its 3 s budget to spare.
    assert {:ok, :completed} =
             Inbox.transact(3_000, fn ->
               for _ <- 1..4 do
                 Repo.query!("SELECT pg_sleep(1.2)")
               end

               :completed
             end)

    assert %{rows: [[^backend]]} = Repo.query!("SELECT pg_backend_pid()")

    assert {:error,
            {:store_unavailable,
             %Postgrex.Error{
               postgres: %{
                 pg_code: "57014",
                 message: "canceling statement due to statement timeout"
               }
             }}} =
             Inbox.transact(100, fn ->
               Repo.query!("SELECT pg_sleep(0.3)")
             end)

    assert %{rows: [[^backend]]} = Repo.query!("SELECT pg_backend_pid()")
  end

  @tag sandbox: :unboxed
  test "completion preserves a store failure that occurs before its deadline" do
    keys = [{Ash.UUID.generate(), "synthetic-missing-receipt"}]

    Repo.query!(
      "ALTER TABLE platform.alert_evaluation_receipts RENAME TO synthetic_unavailable_alert_receipts"
    )

    try do
      assert {:error, reason} = Completion.await(keys, 5_000)
      refute reason == :evaluation_completion_timeout
    after
      Repo.query!(
        "ALTER TABLE platform.synthetic_unavailable_alert_receipts RENAME TO alert_evaluation_receipts"
      )
    end
  end
end
