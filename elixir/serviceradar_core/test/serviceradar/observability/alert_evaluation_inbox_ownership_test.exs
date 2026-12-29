defmodule ServiceRadar.Observability.AlertEvaluationInboxOwnershipTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.AlertInbox

  alias ServiceRadar.Observability.StatefulAlertEngine.Completion
  alias ServiceRadar.Observability.StatefulAlertEngine.Inbox
  alias ServiceRadar.Observability.StatefulAlertEngine.Owner
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Observability.StatefulAlertRuleState
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration
  @time ~U[2026-01-01 00:00:00.000000Z]

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup {ServiceRadar.TestSupport.AlertInbox, :setup_inbox}

  @tag sandbox: :unboxed
  test "a blocked owner neither delays another rule nor loses its input when killed", %{
    rule: rule,
    actor: actor
  } do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{
          match: %{"body_contains" => "slow"},
          threshold: 2,
          alert: %{"title" => "Synthetic slow owner"}
        },
        actor: actor
      )
      |> Ash.update!()

    initial = %{event() | message: "slow initial"}
    assert {:ok, [_]} = Inbox.admit(:event, [initial])
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)

    assert [snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    fast =
      StatefulAlertRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: rule.name <> "-fast",
          signal: :event,
          match: %{"body_contains" => "fast"},
          group_by: [],
          threshold: 1,
          alert: %{"title" => "Synthetic independent owner"},
          window_seconds: 120,
          bucket_seconds: 60
        },
        actor: actor
      )
      |> Ash.create!()

    slow_input = %{event() | message: "slow pending"}
    assert {:ok, [_]} = Inbox.admit(:event, [slow_input])

    parent = self()

    {locker, lock_monitor} =
      spawn_monitor(fn ->
        Repo.transaction(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")

          Repo.query!(
            "SELECT id FROM platform.stateful_alert_rule_states WHERE id = $1 FOR UPDATE",
            [Ecto.UUID.dump!(snapshot.id)]
          )

          send(parent, {:snapshot_locked, self(), backend})

          receive do
            :release -> :ok
          after
            15_000 -> raise "synthetic row lock was not released"
          end
        end)
      end)

    on_exit(fn -> if Process.alive?(locker), do: Process.exit(locker, :kill) end)
    assert_receive {:snapshot_locked, ^locker, backend}, 5_000

    {blocked, owner_monitor} =
      spawn_monitor(fn ->
        send(parent, {:blocked_owner_returned, Owner.advance(rule.id)})
      end)

    on_exit(fn -> if Process.alive?(blocked), do: Process.exit(blocked, :kill) end)

    assert wait_until(
             fn ->
               Repo.query!(
                 "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid)))",
                 [backend]
               ).rows == [[true]]
             end,
             5_000
           )

    # The slow owner is actually blocked on its snapshot row. Both durable
    # acceptance and another rule's committed effects finish before release.
    assert {:ok, [_]} = Inbox.admit(:event, [%{event() | message: "fast independent"}])
    assert {:ok, {:processed, :completed}} = Owner.advance(fast.id)

    assert [%{bucket_counts: %{"1767225600" => 1}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^fast.id)
             |> Ash.read!(actor: actor)

    assert Process.alive?(blocked)
    refute_receive {:blocked_owner_returned, _}, 0

    # A synthetic burst distinguishes durable acknowledgement from effects:
    # the blocked rule remains pending while the independent rule drains.
    burst_size = 16
    fast_burst = Enum.map(1..burst_size, fn _ -> %{event() | message: "fast synthetic burst"} end)
    slow_burst = Enum.map(1..burst_size, fn _ -> %{event() | message: "slow synthetic burst"} end)

    {admission_us, {:ok, burst_keys}} =
      :timer.tc(fn -> Inbox.admit(:event, fast_burst ++ slow_burst) end)

    assert length(burst_keys) == burst_size * 2

    %{rows: [[pending_count, pending_bytes]]} =
      Repo.query!(
        "SELECT count(*), sum(payload_bytes)::bigint FROM platform.alert_evaluation_work WHERE rule_id = ANY($1::uuid[])",
        [[Ecto.UUID.dump!(rule.id), Ecto.UUID.dump!(fast.id)]]
      )

    assert pending_count == burst_size * 2 + 1
    assert pending_bytes > 0

    {effect_us, :ok} =
      :timer.tc(fn ->
        Enum.each(fast_burst, fn _ ->
          assert {:ok, {:processed, :completed}} = Owner.advance(fast.id)
        end)
      end)

    assert [] = work(fast, actor)
    assert length(work(rule, actor)) == burst_size + 1
    assert alert_count(fast.id) == 1
    assert history_count(fast.id) == 1
    refute_receive {:blocked_owner_returned, _}, 0

    %{rows: [[blocked_connections]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid))",
        [backend]
      )

    assert blocked_connections > 0

    IO.puts(
      "ALERT_EVALUATION_SYNTHETIC_LOAD " <>
        Jason.encode!(%{
          input_records: burst_size * 2,
          accepted_rule_occurrences: length(burst_keys),
          rejected_rule_occurrences: 0,
          admission_us: admission_us,
          independent_effect_us: effect_us,
          independent_effects_per_second: burst_size * 1_000_000 / max(effect_us, 1),
          queued_count: pending_count,
          queued_bytes: pending_bytes,
          blocked_owner_connections: blocked_connections,
          configured_repo_pool_size: Repo.config()[:pool_size],
          consumer: "real database owners driven by fixture"
        })
    )

    Process.exit(blocked, :kill)
    assert_receive {:DOWN, ^owner_monitor, :process, ^blocked, :killed}, 5_000
    send(locker, :release)
    assert_receive {:DOWN, ^lock_monitor, :process, ^locker, :normal}, 5_000

    assert length(work(rule, actor)) == burst_size + 1
    assert hd(work(rule, actor)).position == 2
    # The killed owner must leave its input accepted and all lifecycle effects
    # absent. Recovery commits those effects exactly once after lock release.
    assert alert_count(rule.id) == 0
    assert history_count(rule.id) == 0
    # The kill DOWN fires when the owner process dies, but its database
    # transaction rolls back asynchronously; the rule fence stays busy until
    # that rollback finishes. Wait for the fence itself before advancing.
    assert wait_until(fn -> fence_free?(rule.id) end, 5_000)
    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert alert_count(rule.id) == 1
    assert history_count(rule.id) == 1

    Enum.each(slow_burst, fn _ ->
      assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    end)

    assert [%{bucket_counts: %{"1767225600" => occurrence_count}}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert occurrence_count == burst_size + 2

    assert {:ok, replay_keys} = Inbox.admit(:event, [slow_input | slow_burst])
    assert length(replay_keys) == burst_size + 1
    assert [] = work(rule, actor)
    assert {:ok, :empty} = Owner.advance(rule.id)
    assert alert_count(rule.id) == 1
    assert history_count(rule.id) == 1
  end

  @tag sandbox: :unboxed
  test "failed alert creation and recovery preserve accepted work and commit lifecycle effects once",
       %{
         rule: rule,
         actor: actor
       } do
    rule =
      rule
      |> Ash.Changeset.for_update(
        :update,
        %{
          threshold: 1,
          match: %{"body_contains" => "down", "recovery" => %{"body_contains" => "ready"}},
          alert: %{"title" => rule.name}
        },
        actor: actor
      )
      |> Ash.update!()

    opened = %{event() | message: "synthetic down"}
    assert {:ok, keys} = Inbox.admit(:event, [opened])

    Repo.query!(
      "ALTER TABLE platform.alerts ADD CONSTRAINT synthetic_alert_creation_fault CHECK (title <> '#{rule.name}')"
    )

    try do
      assert {:error, {:evaluation_failed, _, _}} = Owner.advance(rule.id)
      assert [_] = work(rule, actor)
      assert alert_count(rule.id) == 0
      assert history_count(rule.id) == 0

      assert [] =
               StatefulAlertRuleState
               |> Ash.Query.filter(rule_id == ^rule.id)
               |> Ash.read!(actor: actor)
    after
      Repo.query!("ALTER TABLE platform.alerts DROP CONSTRAINT synthetic_alert_creation_fault")
    end

    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, [%{disposition: :completed}]} = Completion.await(keys, 1_000)
    assert alert_count(rule.id) == 1
    assert history_count(rule.id) == 1

    assert [snapshot] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    cleared = %{event() | message: "synthetic ready", time: DateTime.shift(@time, second: 30)}
    assert {:ok, clear_keys} = Inbox.admit(:event, [cleared])

    Repo.query!(
      "ALTER TABLE platform.alerts ADD CONSTRAINT synthetic_alert_recovery_fault CHECK (id <> '#{snapshot.alert_id}'::uuid OR status <> 'resolved')"
    )

    try do
      assert {:error, {:evaluation_failed, _, _}} = Owner.advance(rule.id)
      assert [_] = work(rule, actor)

      assert [%{alert_id: alert_id}] =
               StatefulAlertRuleState
               |> Ash.Query.filter(rule_id == ^rule.id)
               |> Ash.read!(actor: actor)

      assert alert_id == snapshot.alert_id

      assert Repo.query!("SELECT status FROM platform.alerts WHERE id = $1", [
               Ecto.UUID.dump!(alert_id)
             ]).rows == [
               ["pending"]
             ]

      assert history_count(rule.id) == 1
    after
      Repo.query!("ALTER TABLE platform.alerts DROP CONSTRAINT synthetic_alert_recovery_fault")
    end

    assert {:ok, {:processed, :completed}} = Owner.advance(rule.id)
    assert {:ok, [%{disposition: :completed}]} = Completion.await(clear_keys, 1_000)

    assert Repo.query!("SELECT status FROM platform.alerts WHERE id = $1", [
             Ecto.UUID.dump!(snapshot.alert_id)
           ]).rows == [
             ["resolved"]
           ]

    assert [%{alert_id: nil}] =
             StatefulAlertRuleState
             |> Ash.Query.filter(rule_id == ^rule.id)
             |> Ash.read!(actor: actor)

    assert history_count(rule.id) == 2

    assert {:ok, _} = Inbox.admit(:event, [opened, cleared])
    assert [] = work(rule, actor)
    assert alert_count(rule.id) == 1
    assert history_count(rule.id) == 2
  end
end
