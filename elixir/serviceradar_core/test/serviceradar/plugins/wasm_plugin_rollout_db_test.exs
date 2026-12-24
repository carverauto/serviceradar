defmodule ServiceRadar.Plugins.WasmPluginRolloutDbTest do
  @moduledoc """
  Wasm plugin rollouts for manual and target-policy owners, driven through
  `AddonRolloutCoordinator` with `WasmPluginRolloutArtifact`.

  Owners, packages and plugin results come from `WasmPluginRolloutFixtures`.
  """

  use ServiceRadar.DataCase, async: true

  import ServiceRadar.TestSupport.WasmPluginRolloutFixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.DependencyDiagnostics
  alias ServiceRadar.Edge.AgentConfigGenerator
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutCoordinator
  alias ServiceRadar.Plugins.AddonRolloutTarget
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  @system SystemActor.system(:wasm_plugin_rollout_db_test)
  @partition "default"

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    {:ok, rollout_context!()}
  end

  test "a canary then a batch move overrides and promote the stable package after verified health",
       ctx do
    {policy, [first, second]} = policy_with_members!(ctx, 2)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    assert %{plugin_package_id: previous_id, rollout_plugin_package_id: candidate_id} =
             assignment(first)

    assert previous_id == ctx.previous.id
    assert candidate_id == ctx.candidate.id
    assert %{rollout_plugin_package_id: nil} = assignment(second)

    result!(first, ctx.candidate, "OK", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    # The canary passed, and the next batch carries the candidate while the
    # stable package of every member is still the previous one.
    assert %{plugin_package_id: previous_id, rollout_plugin_package_id: candidate_id} =
             assignment(second)

    assert previous_id == ctx.previous.id
    assert candidate_id == ctx.candidate.id
    assert reload(policy).plugin_package_id == ctx.previous.id

    result!(second, ctx.candidate, "OK", at(ctx, 3))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 4))

    assert %AddonRollout{state: :completed} = reload(rollout)
    assert reload(policy).plugin_package_id == ctx.candidate.id

    for member <- [first, second] do
      assert %{plugin_package_id: stable_id, rollout_plugin_package_id: nil, rollout_id: nil} =
               assignment(member)

      assert stable_id == ctx.candidate.id

      assert %{state: :promoted, reason_code: "candidate_health_verified"} =
               target(rollout, member)
    end
  end

  test "a failing candidate rolls the whole rollout back and clears every override", ctx do
    {policy, [failing, healthy]} = policy_with_members!(ctx, 2)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 2, max_parallel: 2, soak_seconds: 300)
      )

    result!(failing, ctx.candidate, "UNKNOWN", at(ctx, 1))
    result!(healthy, ctx.candidate, "OK", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 3))

    # Both members are back on the previous package before either recovered.
    for member <- [failing, healthy] do
      assert %{rollout_plugin_package_id: nil, rollout_id: nil} = assignment(member)
      assert %{state: :rollback_pending} = target(rollout, member)
    end

    assert %{state: :rolling_back, blocked_reason: "candidate_reported_unhealthy"} =
             reload(rollout)

    result!(failing, ctx.previous, "OK", at(ctx, 4))
    result!(healthy, ctx.previous, "OK", at(ctx, 4))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 5))

    assert %{state: :rolled_back, error: "candidate_reported_unhealthy"} = reload(rollout)
    assert reload(policy).plugin_package_id == ctx.previous.id

    for member <- [failing, healthy] do
      assert assignment(member).plugin_package_id == ctx.previous.id
      assert %{state: :rolled_back} = target(rollout, member)
    end
  end

  test "a target passes without version evidence only when its agent stamps no results", ctx do
    {policy, [silent, stale]} = policy_with_members!(ctx, 2)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 2, max_parallel: 2, soak_seconds: 0)
      )

    # This agent stamps its results, and every one of them still comes from the
    # previous package: it has not loaded the candidate.
    result!(stale, ctx.previous, "OK", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    assert %{state: :succeeded, reason_code: "no_version_evidence"} = target(rollout, silent)
    assert %{state: :waiting_health} = target(rollout, stale)
  end

  test "a downstream ingest failure fails its observation even when its row sorts earlier",
       ctx do
    {policy, [member]} = policy_with_members!(ctx, 1)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    # The agent observed at +1s and the server received the result at +3s; the
    # ingestor writes the failed downstream ingest with the observation's
    # timestamp, so its row is older than the healthy reported row.
    observation = %{observed_at: at(ctx, 1), digest: "example-digest-#{ctx.unique}"}
    result!(member, ctx.candidate, "OK", at(ctx, 3), observation)
    downstream_failure!(member, ctx.candidate, observation)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 4))

    assert %{state: :rolling_back, blocked_reason: "candidate_reported_unhealthy"} =
             reload(rollout)

    assert assignment(member).rollout_plugin_package_id == nil

    assert %{state: :rollback_pending, reason_code: "candidate_reported_unhealthy"} =
             target(rollout, member)
  end

  test "a result whose downstream ingest may still fail waits, then fails with it", ctx do
    {policy, [member]} = policy_with_members!(ctx, 1)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    # Received just now: the ingestor may still be running its handlers.
    received_at = DateTime.utc_now()
    observation = %{observed_at: received_at, digest: "example-pending-#{ctx.unique}"}
    result!(member, ctx.candidate, "OK", received_at, observation)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))
    assert %{state: :waiting_health} = target(rollout, member)

    downstream_failure!(member, ctx.candidate, observation)
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 3))

    assert %{state: :rollback_pending, reason_code: "candidate_reported_unhealthy"} =
             target(rollout, member)
  end

  test "results arriving faster than the settle period are judged by the settled ones", ctx do
    {policy, [steady, failing]} = policy_with_members!(ctx, 2)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 2, max_parallel: 2, soak_seconds: 0)
      )

    # A plugin reporting every 10 seconds: settled results, then the newest one
    # received just now, whose downstream ingest may still be running.
    for member <- [steady, failing], seconds <- [10, 20, 30] do
      result!(member, ctx.candidate, "OK", at(ctx, seconds))
    end

    result!(failing, ctx.candidate, "UNKNOWN", at(ctx, 40))

    for member <- [steady, failing] do
      received_at = DateTime.utc_now()
      observation = %{observed_at: received_at, digest: "example-latest-#{member.id}"}
      result!(member, ctx.candidate, "OK", received_at, observation)
    end

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 50))

    assert %{reason_code: "candidate_health_verified"} = target(rollout, steady)

    assert %{state: :rollback_pending, reason_code: "candidate_reported_unhealthy"} =
             target(rollout, failing)
  end

  test "a downstream ingest that recovered after a failure verifies its observation", ctx do
    {policy, [member]} = policy_with_members!(ctx, 1)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    observation = %{observed_at: at(ctx, 1), digest: "example-recovered-#{ctx.unique}"}
    result!(member, ctx.candidate, "OK", at(ctx, 2), observation)
    downstream_failure!(member, ctx.candidate, observation)
    downstream_recovery!(member, ctx.candidate, observation)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 3))

    assert %AddonRollout{state: :completed} = reload(rollout)

    assert %{state: :promoted, reason_code: "candidate_health_verified"} =
             target(rollout, member)
  end

  test "older results with later agent timestamps do not hide a fresh candidate failure",
       ctx do
    {policy, [member]} = policy_with_members!(ctx, 1)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    # Results of the previous package received before the override, from an
    # agent whose clock has since moved back, outnumber the evidence read.
    for index <- 1..25 do
      observation = %{observed_at: at(ctx, 600 + index), digest: "example-stale-#{index}"}
      result!(member, ctx.previous, "OK", at(ctx, -index), observation)
    end

    result!(member, ctx.candidate, "UNKNOWN", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    assert %{state: :rollback_pending, reason_code: "candidate_reported_unhealthy"} =
             target(rollout, member)
  end

  test "a candidate failure observed by an agent clock far behind the server still fails",
       ctx do
    {policy, [member]} = policy_with_members!(ctx, 1)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    # Received after the override, stamped with an observation time two hours
    # before it.
    observation = %{observed_at: at(ctx, -7_200), digest: "example-behind-#{ctx.unique}"}
    result!(member, ctx.candidate, "UNKNOWN", at(ctx, 1), observation)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    assert %{state: :rollback_pending, reason_code: "candidate_reported_unhealthy"} =
             target(rollout, member)
  end

  test "retracting an assignment during a rollout clears its override and cancels its target",
       ctx do
    {policy, [member]} = policy_with_members!(ctx, 1)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 300)
      )

    assert assignment(member).rollout_id == rollout.id

    operator = %{
      id: "plugin-operator-#{ctx.unique}",
      email: "plugin-operator@example.com",
      role: :operator,
      permissions: MapSet.new(["settings.plugins.manage"])
    }

    policy
    |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: operator)
    |> Ash.update!()

    assert %{
             enabled: false,
             disabled_reason: :owner_disabled,
             rollout_plugin_package_id: nil,
             rollout_id: nil,
             rollout_started_at: nil
           } = assignment(member)

    assert %{state: :canceled, reason_code: "assignment_retracted", error: "owner_disabled"} =
             target(rollout, member)

    # No target ran the candidate, so the rollout ends without moving the
    # disabled owner or its member to it.
    _ = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 1))

    assert %{state: :canceled, blocked_reason: "every_target_canceled"} = reload(rollout)
    assert reload(policy).plugin_package_id == ctx.previous.id
    assert assignment(member).plugin_package_id == ctx.previous.id
  end

  test "a batch launch cancels a target whose assignment was disabled after it was planned",
       ctx do
    {policy, members} = policy_with_members!(ctx, 2)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(policy, ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    {[canary], [later]} = Enum.split_with(members, &(assignment(&1).rollout_id == rollout.id))

    # Disabled underneath the rollout, the way a write that skips the owner's
    # retraction path would leave it: the target still waits to launch.
    Repo.query!(
      "UPDATE platform.plugin_assignments SET enabled = false WHERE id = $1::text::uuid",
      [later.id]
    )

    result!(canary, ctx.candidate, "OK", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    assert %{state: :canceled, reason_code: "assignment_retracted"} = target(rollout, later)
    assert %{rollout_plugin_package_id: nil, rollout_id: nil} = assignment(later)
    refute reload(rollout).state == :paused
  end

  test "a rollout does not start for a candidate revoked after the caller read it", ctx do
    member = manual_member!(ctx)
    read_before_revocation = ctx.candidate

    ctx.candidate
    |> Ash.Changeset.for_update(:revoke, %{denied_reason: "example revocation"})
    |> Ash.update!(actor: @system)

    assert {:error, :candidate_not_eligible} =
             AddonRolloutCoordinator.start(assignment(member), read_before_revocation,
               actor: @system,
               now: ctx.now,
               policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 300)
             )

    assert %{rollout_plugin_package_id: nil, rollout_id: nil} = assignment(member)
  end

  test "promotion keeps a package the owner was moved to during the rollout", ctx do
    member = manual_member!(ctx)
    chosen = package!(ctx.previous.plugin_id, "1.2.0")

    {:ok, rollout} =
      AddonRolloutCoordinator.start(assignment(member), ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 0)
      )

    # An operator selects another version for the assignment while the
    # candidate is still proving itself on it.
    Repo.query!(
      "UPDATE platform.plugin_assignments SET plugin_package_id = $2::text::uuid WHERE id = $1::text::uuid",
      [member.id, chosen.id]
    )

    result!(member, ctx.candidate, "OK", at(ctx, 1))
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))

    assert %{plugin_package_id: stable_id, rollout_plugin_package_id: nil, rollout_id: nil} =
             assignment(member)

    assert stable_id == chosen.id

    assert %{state: :superseded, blocked_reason: "owner_package_changed"} = reload(rollout)
    assert %{state: :canceled} = target(rollout, member)
  end

  test "revoking the candidate rolls its active rollout back", ctx do
    member = manual_member!(ctx)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(assignment(member), ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 300)
      )

    assert assignment(member).rollout_plugin_package_id == ctx.candidate.id

    ctx.candidate
    |> Ash.Changeset.for_update(:revoke, %{denied_reason: "example revocation"})
    |> Ash.update!(actor: @system)

    assert %{state: :rolling_back, blocked_reason: "candidate_revoked"} = reload(rollout)

    assert %{plugin_package_id: stable_id, rollout_plugin_package_id: nil, rollout_id: nil} =
             assignment(member)

    assert stable_id == ctx.previous.id
    assert %{state: :rollback_pending} = target(rollout, member)
  end

  test "config delivery hands the agent the package a rollout override names", ctx do
    member = manual_member!(ctx)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(assignment(member), ctx.candidate,
        actor: @system,
        now: ctx.now,
        policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 300)
      )

    assert delivered_package(member.agent_uid) == {ctx.candidate.id, "1.1.0"}
    assert config_pushes(member) == 1

    assert :ok = AddonRolloutCoordinator.cancel(rollout.id, actor: @system)
    assert delivered_package(member.agent_uid) == {ctx.previous.id, "1.0.0"}
    assert config_pushes(member) == 2
  end

  for state <- [:running, :paused] do
    test "deleting a manual assignment during its #{state} rollout cancels the rollout", ctx do
      member = manual_member!(ctx)

      {:ok, rollout} =
        AddonRolloutCoordinator.start(assignment(member), ctx.candidate,
          actor: @system,
          now: ctx.now,
          policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 300)
        )

      if unquote(state) == :paused do
        assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: @system, now: at(ctx, 1))
        assert %{state: :paused} = reload(rollout)
      end

      member
      |> assignment()
      |> Ash.Changeset.for_destroy(:destroy)
      |> Ash.destroy!(actor: @system)

      _ = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 2))
      _ = AddonRolloutCoordinator.advance(rollout.id, actor: @system, now: at(ctx, 3))

      assert %{state: :canceled, paused_at: nil} = reload(rollout)

      assert [%{state: :canceled, reason_code: "assignment_deleted", plugin_assignment_id: nil}] =
               targets(rollout)
    end
  end

  # Run with the shipped setting, not one the case turns on: tracking owners
  # roll forward by default.
  describe "automatic rollouts for owners tracking the latest approved package" do
    test "approving a newer package starts rollouts for tracking owners only", ctx do
      tracking = member!(ctx, "agent-#{ctx.unique}-tracking", "manual", nil, tracking_owner(ctx))
      pinned = member!(ctx, "agent-#{ctx.unique}-pinned", "manual", nil, package: ctx.candidate)

      {policy, [policy_member]} = policy_with_members!(ctx, 1, tracking_owner(ctx))

      # A credential rule's assignment: step F moves these owners.
      rule_member =
        member!(
          ctx,
          "agent-#{ctx.unique}-rule",
          "policy",
          "network-credential-rule:example-#{ctx.unique}",
          package: ctx.candidate
        )

      newer = staged_package!(ctx.candidate.plugin_id, "1.2.0")
      reconcile!(ctx, 0)
      assert rollouts(:assignment, tracking) == []

      approve!(newer)
      reconcile!(ctx, 1)

      for {source_type, source, member} <- [
            {:assignment, tracking, tracking},
            {:target_policy, policy, policy_member}
          ] do
        assert [%AddonRollout{trigger: :track_latest, candidate_plugin_package_id: candidate_id}] =
                 rollouts(source_type, source)

        assert candidate_id == newer.id
        assert assignment(member).rollout_plugin_package_id == newer.id
      end

      for untouched <- [pinned, rule_member] do
        assert %{plugin_package_id: stable_id, rollout_plugin_package_id: nil} =
                 assignment(untouched)

        assert stable_id == ctx.candidate.id
        assert rollouts(:assignment, untouched) == []
      end
    end

    test "a reconcile re-run or a repeated approval starts no second rollout", ctx do
      tracking =
        member!(ctx, "agent-#{ctx.unique}-tracking", "manual", nil,
          update_policy: "track_latest_approved"
        )

      reconcile!(ctx, 0)
      assert {:error, _already_approved} = approve(ctx.candidate)
      reconcile!(ctx, 1)

      assert [%AddonRollout{state: :running} = rollout] = rollouts(:assignment, tracking)

      result!(tracking, ctx.candidate, "OK", at(ctx, 2))
      reconcile!(ctx, 3)
      reconcile!(ctx, 400)

      assert %AddonRollout{state: :completed} = reload(rollout)
      assert assignment(tracking).plugin_package_id == ctx.candidate.id

      reconcile!(ctx, 401)
      assert [%AddonRollout{id: only_id}] = rollouts(:assignment, tracking)
      assert only_id == rollout.id
    end

    test "a newer approval waits for a running rollout and supersedes a paused one", ctx do
      tracking =
        member!(ctx, "agent-#{ctx.unique}-tracking", "manual", nil,
          update_policy: "track_latest_approved"
        )

      reconcile!(ctx, 0)
      assert [%AddonRollout{state: :running} = running] = rollouts(:assignment, tracking)

      newer = approve!(staged_package!(ctx.candidate.plugin_id, "1.2.0"))
      reconcile!(ctx, 1)

      assert [%AddonRollout{id: running_id}] = rollouts(:assignment, tracking)
      assert running_id == running.id
      assert assignment(tracking).rollout_plugin_package_id == ctx.candidate.id

      assert :ok = AddonRolloutCoordinator.pause(running.id, actor: @system, now: at(ctx, 2))
      reconcile!(ctx, 3)

      assert %{state: :superseded, blocked_reason: "newer_candidate_approved"} = reload(running)

      assert [%AddonRollout{trigger: :track_latest, candidate_plugin_package_id: candidate_id}] =
               :assignment |> rollouts(tracking) |> Enum.reject(&(&1.id == running.id))

      assert candidate_id == newer.id
      assert assignment(tracking).rollout_plugin_package_id == newer.id
    end

    test "a prerelease moves an owner only when selected explicitly", ctx do
      tracking = member!(ctx, "agent-#{ctx.unique}-tracking", "manual", nil, tracking_owner(ctx))
      prerelease = approve!(staged_package!(ctx.candidate.plugin_id, "1.2.0-rc.1"))

      reconcile!(ctx, 0)
      assert rollouts(:assignment, tracking) == []

      assert {:ok, %AddonRollout{trigger: :manual}} =
               AddonRolloutCoordinator.start(assignment(tracking), prerelease,
                 actor: @system,
                 now: at(ctx, 1),
                 policy: batches(canary_size: 1, max_parallel: 1, soak_seconds: 300)
               )

      assert assignment(tracking).rollout_plugin_package_id == prerelease.id
    end
  end

  test "owners tracking the latest approved package stay put when automatic rollouts are turned off",
       ctx do
    set_automatic_rollouts(false)

    tracking =
      member!(ctx, "agent-#{ctx.unique}-tracking", "manual", nil,
        update_policy: "track_latest_approved"
      )

    reconcile!(ctx, 0)

    assert rollouts(:assignment, tracking) == []
    assert %{rollout_plugin_package_id: nil} = assignment(tracking)
  end

  # The setting is global, so the case restores whatever was configured before,
  # including leaving it unset.
  defp set_automatic_rollouts(enabled?) do
    previous = Application.fetch_env(:serviceradar_core, :wasm_plugin_automatic_rollouts)
    Application.put_env(:serviceradar_core, :wasm_plugin_automatic_rollouts, enabled?)

    on_exit(fn ->
      case previous do
        {:ok, value} ->
          Application.put_env(:serviceradar_core, :wasm_plugin_automatic_rollouts, value)

        :error ->
          Application.delete_env(:serviceradar_core, :wasm_plugin_automatic_rollouts)
      end
    end)
  end

  defp targets(rollout) do
    AddonRolloutTarget
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(rollout_id == ^rollout.id)
    |> Ash.read!(actor: @system)
  end

  # Config pushes the agent-config dependency catalog dispatched for the
  # member's assignment.
  defp config_pushes(member) do
    ServiceRadar.TestSupport.drain_dependency_dispatcher_tasks()

    DependencyDiagnostics.recent()
    |> Enum.filter(fn diagnostic ->
      diagnostic.dependency_id == :plugin_assignment_agent_config and
        to_string(diagnostic.resource_id) == member.id and
        diagnostic.affected_agents == [member.agent_uid]
    end)
    |> length()
  end

  defp delivered_package(agent_uid) do
    {:ok, config} = AgentConfigGenerator.generate_config(agent_uid, @partition)
    assert [plugin] = config.plugins
    {plugin.package_id, plugin.version}
  end
end
