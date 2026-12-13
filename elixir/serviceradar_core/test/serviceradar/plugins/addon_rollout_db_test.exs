defmodule ServiceRadar.Plugins.AddonRolloutDbTest do
  use ServiceRadar.DataCase, async: true

  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.AddonAssignment
  alias ServiceRadar.Plugins.AddonPackage
  alias ServiceRadar.Plugins.AddonProfile
  alias ServiceRadar.Plugins.AddonProfileOps
  alias ServiceRadar.Plugins.AddonRollout
  alias ServiceRadar.Plugins.AddonRolloutCoordinator
  alias ServiceRadar.Plugins.AddonRolloutTarget
  alias ServiceRadar.Plugins.AddonStatus
  alias ServiceRadar.Plugins.AddonUpdatePolicyBackfillWorker
  alias ServiceRadar.Repo

  require Ash.Query

  @moduletag :integration

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  test "backfill dedupe query executes against the oban table without raising" do
    # Regression for issue #4645: Oban.Job.unique_states/1 returns atoms while
    # Oban.Job.state is a :string field; interpolating the atoms raised
    # Ecto.Query.CastError on every ensure_scheduled/0 call and crash-looped
    # the core supervision tree in v1.4.24.
    assert is_boolean(AddonUpdatePolicyBackfillWorker.backfill_scheduled?())
  end

  test "a trusted direct assignment advances through an override and promotes only after health" do
    actor = SystemActor.system(:addon_rollout_db_test)
    unique = System.unique_integer([:positive])
    addon_id = "rollout-db-#{unique}"
    agent_uid = "rollout-agent-#{unique}"
    started_at = DateTime.utc_now()

    current = approved_package(addon_id, "1.0.0", actor)
    candidate = approved_package(addon_id, "1.1.0", actor)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_uid,
          name: "Rollout test agent",
          version: "1.4.23",
          capabilities: [],
          host: "127.0.0.1",
          port: 50_051,
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, assignment} =
      AddonAssignment
      |> Ash.Changeset.for_create(
        :create,
        %{
          agent_uid: agent_uid,
          addon_package_id: current.id,
          rollout_policy: %{
            "canary_size" => 1,
            "batch_size" => 1,
            "max_parallel" => 1,
            "soak_seconds" => 0,
            "health_timeout_seconds" => 60,
            "tolerated_failures" => 0
          }
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert assignment.update_policy == :track_latest_approved
    refute assignment.explicit_version_pin

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(assignment, candidate,
               actor: actor,
               now: started_at,
               trigger: :manual
             )

    assignment = get_assignment(assignment.id, actor)
    assert assignment.addon_package_id == current.id
    assert assignment.rollout_package_id == candidate.id
    assert assignment.rollout_id == rollout.id

    observed_at = DateTime.shift(started_at, second: 1)

    {:ok, _status} =
      AddonStatus
      |> Ash.Changeset.for_create(
        :report,
        %{
          agent_uid: agent_uid,
          addon_id: addon_id,
          state: "running",
          active: true,
          version: candidate.version,
          reported_at: observed_at
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: observed_at)

    assert :ok =
             AddonRolloutCoordinator.advance(rollout.id,
               actor: actor,
               now: DateTime.shift(observed_at, second: 1)
             )

    assignment = get_assignment(assignment.id, actor)
    assert assignment.addon_package_id == candidate.id
    assert is_nil(assignment.rollout_package_id)
    assert is_nil(assignment.rollout_id)

    rollout = get_rollout(rollout.id, actor)
    assert rollout.state == :completed
    assert get_rollout_target(rollout.id, actor).state == :promoted
  end

  test "legacy trusted sources are backfilled in a bounded post-startup batch" do
    actor = SystemActor.system(:addon_update_policy_backfill_test)
    unique = System.unique_integer([:positive])
    addon_id = "rollout-backfill-#{unique}"
    agent_uid = "rollout-backfill-agent-#{unique}"
    package = approved_package(addon_id, "1.0.0", actor, ["network-observe"])

    {:ok, assignment} =
      AddonAssignment
      |> Ash.Changeset.for_create(
        :create,
        %{agent_uid: agent_uid, addon_package_id: package.id},
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, profile} =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Rollout backfill profile #{unique}",
          addon_package_id: package.id,
          target_query: "in:agents"
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert assignment.update_policy == :track_latest_approved
    assert profile.update_policy == :track_latest_approved

    Repo.query!(
      """
      UPDATE platform.addon_assignments
      SET update_policy = 'manual_pin',
          capability_ceiling = ARRAY[]::text[],
          update_policy_backfill_pending = TRUE
      WHERE id = ($1::text)::uuid
      """,
      [assignment.id]
    )

    Repo.query!(
      """
      UPDATE platform.addon_profiles
      SET update_policy = 'manual_pin',
          capability_ceiling = ARRAY[]::text[],
          update_policy_backfill_pending = TRUE
      WHERE id = ($1::text)::uuid
      """,
      [profile.id]
    )

    assert {:ok, %{assignments: assignments, profiles: profiles}} =
             AddonUpdatePolicyBackfillWorker.backfill_batch(Repo, 100)

    assert assignments >= 1
    assert profiles >= 1

    assignment = get_assignment(assignment.id, actor)
    {:ok, profile} = AddonProfile.get_by_id(profile.id, actor: actor)

    assert assignment.update_policy == :track_latest_approved
    assert assignment.capability_ceiling == ["network-observe"]
    assert profile.update_policy == :track_latest_approved
    assert profile.capability_ceiling == ["network-observe"]

    assert %{rows: [[false]]} =
             Repo.query!(
               "SELECT update_policy_backfill_pending FROM platform.addon_assignments WHERE id = ($1::text)::uuid",
               [assignment.id]
             )

    assert %{rows: [[false]]} =
             Repo.query!(
               "SELECT update_policy_backfill_pending FROM platform.addon_profiles WHERE id = ($1::text)::uuid",
               [profile.id]
             )
  end

  test "reconcile repairs a non-explicit first-party profile stranded on a staged package" do
    actor = SystemActor.system(:addon_rollout_profile_recovery_test)
    unique = System.unique_integer([:positive])
    addon_id = "rollout-profile-recovery-#{unique}"
    previous = approved_package(addon_id, "1.0.0", actor, ["network-observe"])
    stranded = staged_package(addon_id, "1.1.0", actor)
    candidate = approved_package(addon_id, "1.2.0", actor, ["network-observe"])

    {:ok, profile} =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Stranded first-party profile #{unique}",
          addon_package_id: previous.id,
          target_query: "in:agents"
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    Repo.query!(
      """
      UPDATE platform.addon_profiles
      SET addon_package_id = ($1::text)::uuid,
          update_policy = 'manual_pin',
          explicit_version_pin = FALSE,
          capability_ceiling = ARRAY[]::text[]
      WHERE id = ($2::text)::uuid
      """,
      [stranded.id, profile.id]
    )

    assert {:ok, %{recovered_sources: 1, started: 1}} =
             AddonRolloutCoordinator.reconcile(actor: actor)

    {:ok, profile} = AddonProfile.get_by_id(profile.id, actor: actor)
    assert profile.update_policy == :track_latest_approved
    assert profile.capability_ceiling == ["network-observe"]
    assert profile.addon_package_id == candidate.id
  end

  test "a candidate refused for a new device is reconsidered once its rebuild withdraws the device" do
    actor = SystemActor.system(:addon_rollout_device_scope_test)
    unique = System.unique_integer([:positive])
    addon_id = "rollout-device-scope-#{unique}"
    previous = approved_package(addon_id, "1.0.0", actor, ["network-observe"])

    candidate =
      approved_package(addon_id, "1.1.0", actor, ["network-observe"], %{
        requires: %{"platforms" => ["linux"], "devices" => ["/dev/tpmrm0"]}
      })

    {:ok, profile} =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Device scope profile #{unique}",
          addon_package_id: previous.id,
          target_query: "in:agents"
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    Repo.query!(
      """
      UPDATE platform.addon_profiles
      SET update_policy = 'track_latest_approved',
          explicit_version_pin = FALSE,
          capability_ceiling = ARRAY['network-observe']::text[]
      WHERE id = ($1::text)::uuid
      """,
      [profile.id]
    )

    profile_id = profile.id

    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor)

    assert [
             %{
               id: blocked_id,
               source_id: ^profile_id,
               state: :failed,
               blocked_reason: "device_review_required"
             }
           ] = candidate_rollouts(candidate.id, actor)

    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor)
    assert [%{id: ^blocked_id}] = candidate_rollouts(candidate.id, actor)
    assert get_profile(profile_id, actor).addon_package_id == previous.id

    Repo.query!(
      ~s|UPDATE platform.addon_packages SET requires = '{"platforms": ["linux"]}'::jsonb WHERE id = ($1::text)::uuid|,
      [candidate.id]
    )

    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor)

    assert [%{source_id: ^profile_id, state: :completed, blocked_reason: nil}] =
             candidate.id |> candidate_rollouts(actor) |> Enum.reject(&(&1.id == blocked_id))

    assert get_profile(profile_id, actor).addon_package_id == candidate.id
  end

  test "pause, resume, and cancel preserve the stable package and clear the candidate override" do
    actor = SystemActor.system(:addon_rollout_pause_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)
    assert get_rollout(rollout.id, actor).state == :paused

    assert :ok = AddonRolloutCoordinator.resume(rollout.id, actor: actor)
    assert get_rollout(rollout.id, actor).state == :running

    assert :ok = AddonRolloutCoordinator.cancel(rollout.id, actor: actor)

    assignment = get_assignment(fixture.assignment.id, actor)
    assert assignment.addon_package_id == fixture.current.id
    assert is_nil(assignment.rollout_package_id)
    assert is_nil(assignment.rollout_id)
    assert get_rollout(rollout.id, actor).state == :canceled
    assert get_rollout_target(rollout.id, actor).state == :canceled
  end

  # GitHub #4463 / #4473: once any rollout had targeted an assignment, the
  # target's RESTRICT foreign key made the assignment (and the profile owning
  # it) undeletable, surfacing as an opaque Ash.Error.Unknown.
  test "an active rollout blocks deleting its assignment; a finished one keeps its history" do
    actor = SystemActor.system(:addon_rollout_delete_assignment_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert {:error, %Invalid{} = error} =
             fixture.assignment.id |> get_assignment(actor) |> Ash.destroy(actor: actor)

    assert Exception.message(error) =~ "held by active rollout #{rollout.id}"

    assert :ok = AddonRolloutCoordinator.cancel(rollout.id, actor: actor)

    assert :ok =
             fixture.assignment.id |> get_assignment(actor) |> Ash.destroy(actor: actor)

    assert is_nil(get_assignment(fixture.assignment.id, actor))

    target = get_rollout_target(rollout.id, actor)
    assert target.state == :canceled
    assert is_nil(target.assignment_id)
    assert target.agent_uid == fixture.agent_uid
  end

  test "an active rollout blocks deleting its profile; a finished one does not" do
    actor = SystemActor.system(:addon_rollout_delete_profile_test)
    fixture = profile_rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert {:error, %Invalid{} = error} =
             fixture.profile.id |> get_profile(actor) |> Ash.destroy(actor: actor)

    assert Exception.message(error) =~ "held by active rollout #{rollout.id}"

    assert :ok = AddonRolloutCoordinator.cancel(rollout.id, actor: actor)

    for assignment <- profile_assignments(fixture.profile.id, actor) do
      assert :ok = Ash.destroy(assignment, actor: actor)
    end

    assert :ok = fixture.profile.id |> get_profile(actor) |> Ash.destroy(actor: actor)

    assert rollout.id |> list_rollout_targets(actor) |> length() == 2
  end

  # openspec/changes/fix-stuck-addon-rollouts. Four rollouts sat paused on the
  # demo fleet for 19 days naming a candidate version the fleet already ran.
  test "a rollout whose candidate the fleet already runs is reaped as superseded" do
    actor = SystemActor.system(:addon_rollout_supersede_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)
    assert get_rollout(rollout.id, actor).state == :paused

    # The agent reached the candidate by some other route entirely.
    later = DateTime.shift(fixture.started_at, minute: 1)
    report_status(fixture, fixture.candidate.version, "running", true, later, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)

    reaped = get_rollout(rollout.id, actor)
    assert reaped.state == :superseded
    assert reaped.blocked_reason == "fleet_already_on_candidate"

    # Terminal: none of the operator actions apply any more.
    assert {:error, :rollout_not_paused} =
             AddonRolloutCoordinator.resume(rollout.id, actor: actor)

    assert {:error, :rollout_not_active} =
             AddonRolloutCoordinator.cancel(rollout.id, actor: actor)
  end

  test "a fleet already past the candidate is reaped without rolling anything back" do
    actor = SystemActor.system(:addon_rollout_supersede_ahead_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)

    # workload-identity's shape: candidate 0.1.5, agents already on 0.1.7.
    later = DateTime.shift(fixture.started_at, minute: 1)
    report_status(fixture, "1.2.0", "running", true, later, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)

    reaped = get_rollout(rollout.id, actor)
    assert reaped.state == :superseded
    refute get_rollout_target(rollout.id, actor).state in [:rolled_back, :rollback_pending]
  end

  test "an advancing rollout that reaches the candidate completes rather than being superseded" do
    actor = SystemActor.system(:addon_rollout_not_superseded_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    # Reaping on observed version alone cannot tell "the fleet converged
    # elsewhere" from "this rollout just delivered the candidate". Without the
    # paused precondition this hijacked three existing rollout tests, turning
    # healthy promotions into supersessions.
    later = DateTime.shift(fixture.started_at, minute: 1)
    report_status(fixture, fixture.candidate.version, "running", true, later, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)
    refute get_rollout(rollout.id, actor).state == :superseded
  end

  test "a partially converged rollout is left alone" do
    actor = SystemActor.system(:addon_rollout_partial_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    # scalibr's shape: candidate 0.1.3 while the fleet sits on 0.1.2. Lexically
    # "1.0.5" >= "1.1.0" is false, but so is the semantic comparison -- this
    # asserts the version check is not fooled either way.
    later = DateTime.shift(fixture.started_at, minute: 1)
    report_status(fixture, "1.0.5", "running", true, later, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)
    refute get_rollout(rollout.id, actor).state == :superseded
  end

  test "a running candidate reporting only an advisory degradation still converges" do
    actor = SystemActor.system(:addon_rollout_advisory_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    # anomaly's shape on ns01-ns05: running the candidate, reporting only that
    # the host has not delegated the cpu cgroup controller. Before the gate fix
    # this failed as candidate_reported_unhealthy.
    later = DateTime.shift(fixture.started_at, minute: 1)

    {:ok, _} =
      AddonStatus
      |> Ash.Changeset.for_create(
        :report,
        %{
          agent_uid: fixture.agent_uid,
          addon_id: fixture.addon_id,
          state: "running",
          active: true,
          version: fixture.candidate.version,
          degradation_reason:
            "resource limits not enforced: enable parent controllers for addon cgroup root " <>
              "/sys/fs/cgroup/serviceradar.slice/serviceradar-addons.slice",
          reported_at: later
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)

    refute get_rollout_target(rollout.id, actor).state in [:rolled_back, :rollback_pending],
           "an advisory degradation must not fail the candidate"
  end

  test "candidate failure rolls the target back and requires fresh prior-version recovery evidence" do
    actor = SystemActor.system(:addon_rollout_failure_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 1)
    report_status(fixture, fixture.candidate.version, "unhealthy", false, failed_at, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)
    assert get_rollout(rollout.id, actor).state == :paused
    assert get_rollout_target(rollout.id, actor).state == :rollback_pending
    assert is_nil(get_assignment(fixture.assignment.id, actor).rollout_package_id)

    recovered_at = DateTime.shift(failed_at, second: 1)
    report_status(fixture, fixture.current.version, "running", true, recovered_at, actor)

    assert :ok =
             AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: recovered_at)

    assert get_rollout(rollout.id, actor).state == :paused
    assert :ok = AddonRolloutCoordinator.resume(rollout.id, actor: actor, now: recovered_at)
    assert get_rollout(rollout.id, actor).state == :failed
    assert get_rollout_target(rollout.id, actor).state == :rolled_back
    assert get_assignment(fixture.assignment.id, actor).addon_package_id == fixture.current.id
  end

  test "an authorized retry creates a fresh attempt without discarding failed rollout evidence" do
    actor = SystemActor.system(:addon_rollout_retry_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 1)
    report_status(fixture, fixture.candidate.version, "unhealthy", false, failed_at, actor)
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    recovered_at = DateTime.shift(failed_at, second: 1)
    report_status(fixture, fixture.current.version, "running", true, recovered_at, actor)
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: recovered_at)
    assert :ok = AddonRolloutCoordinator.resume(rollout.id, actor: actor, now: recovered_at)
    assert get_rollout(rollout.id, actor).state == :failed

    retry_at = DateTime.shift(recovered_at, second: 1)

    assert {:ok, retried} =
             AddonRolloutCoordinator.retry(rollout.id, actor: actor, now: retry_at)

    assert retried.id != rollout.id
    assert retried.trigger == :retry
    assert retried.state == :running
    assert get_rollout(rollout.id, actor).state == :failed
    assert get_rollout_target(retried.id, actor).state == :waiting_health

    assignment = get_assignment(fixture.assignment.id, actor)
    assert assignment.addon_package_id == fixture.current.id
    assert assignment.rollout_package_id == fixture.candidate.id
    assert assignment.rollout_id == retried.id
  end

  test "retry vacates a leftover succeeded target before inserting a new canary" do
    actor = SystemActor.system(:addon_rollout_retry_succeeded_slot_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    target = get_rollout_target(rollout.id, actor)
    failed_at = DateTime.shift(fixture.started_at, second: 1)

    {:ok, _} =
      target
      |> Ash.Changeset.for_update(:update, %{state: :succeeded, completed_at: failed_at})
      |> Ash.update(actor: actor)

    {:ok, _} =
      rollout.id
      |> get_rollout(actor)
      |> Ash.Changeset.for_update(:update, %{
        state: :failed,
        completed_at: failed_at,
        blocked_reason: "candidate_health_timeout"
      })
      |> Ash.update(actor: actor)

    retry_at = DateTime.shift(failed_at, second: 1)

    assert {:ok, retried} =
             AddonRolloutCoordinator.retry(rollout.id, actor: actor, now: retry_at)

    assert retried.id != rollout.id
    assert retried.trigger == :retry
    assert get_rollout_target(rollout.id, actor).state == :promoted
    assert get_rollout_target(retried.id, actor).state == :waiting_health
  end

  test "whole-rollout rollback restores prior desired state before becoming terminal" do
    actor = SystemActor.system(:addon_rollout_whole_rollback_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert :ok =
             AddonRolloutCoordinator.rollback(rollout.id,
               actor: actor,
               now: DateTime.shift(fixture.started_at, second: 1)
             )

    assert get_rollout(rollout.id, actor).state == :rolling_back
    assert get_rollout_target(rollout.id, actor).state == :rollback_pending

    recovered_at = DateTime.shift(fixture.started_at, second: 2)
    report_status(fixture, fixture.current.version, "running", true, recovered_at, actor)

    assert :ok =
             AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: recovered_at)

    assert get_rollout(rollout.id, actor).state == :rolled_back
    assert get_assignment(fixture.assignment.id, actor).addon_package_id == fixture.current.id
  end

  # Demo ran seven sources 17-19 days behind because one decommissioned agent
  # held every rollout paused. ocsf_agents rows are never deleted, so the dead
  # host stayed a target, failed its health deadline, and landed :rolled_back --
  # and the reap asked it for a status it could never report.
  test "a paused rollout is reaped once its live targets converge despite a dead peer" do
    actor = SystemActor.system(:addon_rollout_dead_peer_supersede_test)
    fixture = profile_rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)

    targets = list_rollout_targets(rollout.id, actor)
    assert length(targets) == 2
    dead = Enum.find(targets, &(&1.agent_uid == fixture.dead_uid))

    # What a never-reporting host leaves behind once its deadline elapses.
    {:ok, _} =
      dead
      |> Ash.Changeset.for_update(
        :update,
        %{state: :rolled_back, reason_code: "rollback_recovery_unverified"},
        actor: actor
      )
      |> Ash.update(actor: actor)

    # The live half of the fleet is on the candidate. The dead peer never reports.
    later = DateTime.shift(fixture.started_at, minute: 1)
    report_status_for(fixture.addon_id, fixture.live_uid, fixture.candidate.version, later, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)

    reaped = get_rollout(rollout.id, actor)
    assert reaped.state == :superseded
    assert reaped.blocked_reason == "fleet_already_on_candidate"
  end

  # The agent reports the add-on it is RUNNING. Until it has applied the override
  # that is the previous version, and its state says nothing about the candidate.
  # Failing the target on it rolled back an agent that had not been handed the
  # candidate yet: on demo a wedged 0.3.10 reporting unhealthy failed the 0.3.11
  # target for its host 31 s after the override, before the agent had polled.
  test "an unhealthy report from the previous version does not fail the candidate" do
    actor = SystemActor.system(:addon_rollout_stale_failure_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    stale_at = DateTime.shift(fixture.started_at, second: 1)
    report_status(fixture, fixture.current.version, "unhealthy", false, stale_at, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: stale_at)
    refute get_rollout(rollout.id, actor).state == :paused
    assert get_rollout_target(rollout.id, actor).state == :waiting_health
    assert get_assignment(fixture.assignment.id, actor).rollout_package_id == fixture.candidate.id

    ready_at = DateTime.shift(stale_at, second: 1)
    report_status(fixture, fixture.candidate.version, "running", true, ready_at, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: ready_at)
    assert get_rollout(rollout.id, actor).state == :completed
    assert get_assignment(fixture.assignment.id, actor).addon_package_id == fixture.candidate.id
  end

  # Superseding ends a rollout, so it has to leave the source where completing it
  # would: on the candidate, overrides cleared, target slots released. It did none
  # of that. On demo the anomaly profile stayed on 0.3.10 while seven agents ran
  # 0.3.11 through orphaned overrides, the catalog showed 0.3.11 assigned to
  # nobody, and reconcile tried to start the same rollout every 30 s into the
  # slots the superseded one still held.
  test "superseding a rollout promotes its source and releases its target slots" do
    actor = SystemActor.system(:addon_rollout_supersede_promotes_test)
    {fixture, rollout, later} = superseded_profile_rollout(actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: later)

    assert get_rollout(rollout.id, actor).state == :superseded
    assert_source_finished(fixture, rollout, actor)
  end

  # Rollouts superseded before the fix above are already terminal, so advance/2
  # never looks at them again. Reconcile has to finish them, or every deployment
  # that hit a supersede keeps its source stranded until someone edits the rows.
  test "reconcile finishes a rollout that was superseded without promoting its source" do
    actor = SystemActor.system(:addon_rollout_supersede_repair_test)
    {fixture, rollout, later} = superseded_profile_rollout(actor)

    # The end state the old supersede left behind.
    {:ok, _} =
      rollout
      |> Ash.Changeset.for_update(
        :update,
        %{state: :superseded, blocked_reason: "fleet_already_on_candidate", completed_at: later},
        actor: actor
      )
      |> Ash.update(actor: actor)

    assert get_profile(fixture.profile.id, actor).addon_package_id == fixture.current.id

    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor, now: later)

    assert_source_finished(fixture, rollout, actor)
  end

  defp superseded_profile_rollout(actor) do
    fixture = profile_rollout_fixture(actor)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
        actor: actor,
        now: fixture.started_at,
        trigger: :manual
      )

    :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)

    dead =
      rollout.id
      |> list_rollout_targets(actor)
      |> Enum.find(&(&1.agent_uid == fixture.dead_uid))

    {:ok, _} =
      dead
      |> Ash.Changeset.for_update(
        :update,
        %{state: :rolled_back, reason_code: "rollback_recovery_unverified"},
        actor: actor
      )
      |> Ash.update(actor: actor)

    later = DateTime.shift(fixture.started_at, minute: 1)
    report_status_for(fixture.addon_id, fixture.live_uid, fixture.candidate.version, later, actor)

    {fixture, rollout, later}
  end

  for source_type <- [:assignment, :profile] do
    test "a newer approved candidate replaces a failed paused #{source_type} rollout and promotes after health" do
      actor = SystemActor.system(:addon_rollout_newer_candidate_test)

      fixture =
        if unquote(source_type) == :profile,
          do: profile_rollout_fixture(actor),
          else: rollout_fixture(actor)

      source = Map.fetch!(fixture, unquote(source_type))

      source =
        if unquote(source_type) == :profile do
          {:ok, updated} =
            source
            |> Ash.Changeset.for_update(
              :update,
              %{
                rollout_policy: %{
                  "canary_size" => 2,
                  "batch_size" => 2,
                  "max_parallel" => 2,
                  "soak_seconds" => 0,
                  "health_timeout_seconds" => 60,
                  "tolerated_failures" => 0
                }
              }
            )
            |> Ash.update(actor: actor)

          updated
        else
          source
        end

      started_at = fixture.started_at

      {:ok, paused} =
        AddonRolloutCoordinator.start(source, fixture.candidate, actor: actor, now: started_at)

      targets = list_rollout_targets(paused.id, actor)
      failed_at = DateTime.shift(started_at, second: 1)

      for target <- targets do
        report_status(
          %{addon_id: fixture.addon_id, agent_uid: target.agent_uid},
          fixture.candidate.version,
          "unhealthy",
          false,
          failed_at,
          actor
        )
      end

      assert :ok = AddonRolloutCoordinator.advance(paused.id, actor: actor, now: failed_at)
      assert get_rollout(paused.id, actor).state == :paused

      recovered_at = DateTime.shift(started_at, second: 2)

      # report_status/6, not report_status_for/5: the unhealthy failure above
      # upserted degradation_reason "test_failure" on the shared
      # {agent_uid, addon_id} identity, and evaluate_rollback_target gates on
      # supervision_ready?/2, which requires no degradation. report_status/6
      # rewrites degradation_reason (nil for a running report) while
      # report_status_for/5 would leave the stale failure reason in place and
      # the targets would never reach :rolled_back.
      for target <- targets do
        report_status(
          %{addon_id: fixture.addon_id, agent_uid: target.agent_uid},
          fixture.current.version,
          "running",
          true,
          recovered_at,
          actor
        )
      end

      assert :ok = AddonRolloutCoordinator.advance(paused.id, actor: actor, now: recovered_at)
      assert Enum.any?(list_rollout_targets(paused.id, actor), &(&1.state == :rolled_back))

      replacement = approved_package(fixture.addon_id, "1.2.0", actor)

      assert {:ok, %{started: 1}} =
               AddonRolloutCoordinator.reconcile(
                 actor: actor,
                 now: DateTime.shift(started_at, second: 3)
               )

      superseded = get_rollout(paused.id, actor)
      assert superseded.state == :superseded
      assert superseded.blocked_reason == "newer_candidate_approved"
      assert superseded.error == "candidate_reported_unhealthy"

      assert Enum.all?(
               list_rollout_targets(paused.id, actor),
               &(&1.state in [:rolled_back, :canceled, :excluded])
             )

      latest =
        AddonRollout
        |> Ash.Query.for_read(:read)
        |> Ash.Query.filter(source_id == ^source.id and candidate_package_id == ^replacement.id)
        |> Ash.read_one!(actor: actor)

      assert latest.previous_package_id == fixture.current.id

      persisted_source =
        if unquote(source_type) == :profile,
          do: get_profile(source.id, actor),
          else: get_assignment(source.id, actor)

      assert persisted_source.addon_package_id == fixture.current.id

      # A repeated pass cannot revive the failed package or duplicate the new
      # attempt. Actual fresh candidate reports then drive the owning health gate.
      assert {:ok, %{started: 0}} =
               AddonRolloutCoordinator.reconcile(
                 actor: actor,
                 now: DateTime.shift(started_at, second: 3)
               )

      for offset <- 4..5 do
        observed_at = DateTime.shift(started_at, second: offset)

        for target <- targets do
          report_status_for(
            fixture.addon_id,
            target.agent_uid,
            replacement.version,
            observed_at,
            actor
          )
        end

        assert :ok = AddonRolloutCoordinator.advance(latest.id, actor: actor, now: observed_at)
      end

      assert get_rollout(latest.id, actor).state == :completed

      persisted_source =
        if unquote(source_type) == :profile,
          do: get_profile(source.id, actor),
          else: get_assignment(source.id, actor)

      assert persisted_source.addon_package_id == replacement.id

      # Direct assignments are rewritten by the rollout itself; profile members
      # converge through the profile reconciler (whose assignment keys differ
      # from this fixture's hand-built rows), so the rollout's contract for a
      # profile source is the moved profile, promoted targets, and cleared
      # overrides -- the same contract assert_source_finished checks.
      for target <- list_rollout_targets(latest.id, actor) do
        assert target.state == :promoted
        assignment = get_assignment(target.assignment_id, actor)
        assert is_nil(assignment.rollout_id)
        assert is_nil(assignment.rollout_package_id)

        if unquote(source_type) == :assignment do
          assert assignment.addon_package_id == replacement.id
        end
      end

      if unquote(source_type) == :profile do
        for assignment <- profile_assignments(source.id, actor) do
          assert is_nil(assignment.rollout_package_id)
          assert is_nil(assignment.rollout_id)
        end
      end
    end
  end

  test "an in-flight candidate is not superseded by a newer approved version" do
    actor = SystemActor.system(:addon_rollout_running_replacement_test)
    fixture = rollout_fixture(actor)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
        actor: actor,
        now: fixture.started_at
      )

    approved_package(fixture.addon_id, "1.2.0", actor)
    assert {:ok, %{started: 0}} = AddonRolloutCoordinator.reconcile(actor: actor)
    assert get_rollout(rollout.id, actor).state == :running
    assert get_assignment(fixture.assignment.id, actor).rollout_package_id == fixture.candidate.id
  end

  test "unapproved or privilege-expanding replacements do not supersede a paused candidate" do
    actor = SystemActor.system(:addon_rollout_replacement_security_test)
    fixture = rollout_fixture(actor)

    {:ok, rollout} =
      AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
        actor: actor,
        now: fixture.started_at
      )

    replacement = staged_package(fixture.addon_id, "1.2.0", actor)
    assert {:ok, %{started: 0}} = AddonRolloutCoordinator.reconcile(actor: actor)
    assert get_rollout(rollout.id, actor).state == :running
    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)
    assert {:ok, %{started: 0}} = AddonRolloutCoordinator.reconcile(actor: actor)
    assert get_rollout(rollout.id, actor).state == :paused

    {:ok, _} =
      replacement
      |> Ash.Changeset.for_update(
        :approve,
        %{approved_capabilities: ["network.raw"], approved_by: "system:replacement-test"}
      )
      |> Ash.update(actor: actor)

    assert {:ok, %{started: 0}} = AddonRolloutCoordinator.reconcile(actor: actor)
    assert get_rollout(rollout.id, actor).state == :paused
    assert get_assignment(fixture.assignment.id, actor).rollout_package_id == fixture.candidate.id
  end

  defp assert_source_finished(fixture, rollout, actor) do
    assert get_profile(fixture.profile.id, actor).addon_package_id == fixture.candidate.id

    for target <- list_rollout_targets(rollout.id, actor) do
      refute target.state in [
               :pending,
               :waiting_health,
               :healthy_soak,
               :rollback_pending,
               :succeeded
             ],
             "target #{target.agent_uid} still holds its slot as #{target.state}"
    end

    for assignment <- profile_assignments(fixture.profile.id, actor) do
      assert is_nil(assignment.rollout_package_id),
             "assignment #{assignment.agent_uid} still carries the rollout override"
    end
  end

  # addon_rollout_targets_one_active_target_index counts :succeeded as an active
  # target, so leaving those rows behind on a canceled rollout made every later
  # rollout for the source die on a unique-constraint violation that
  # reconcile_source only logs. Cancelling seven rollouts on demo stranded 26.
  test "cancelling a rollout frees its succeeded targets for the next rollout" do
    actor = SystemActor.system(:addon_rollout_cancel_succeeded_test)
    fixture = profile_rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    targets = list_rollout_targets(rollout.id, actor)
    succeeded = Enum.find(targets, &(&1.agent_uid == fixture.live_uid))

    {:ok, _} =
      succeeded
      |> Ash.Changeset.for_update(:update, %{state: :succeeded}, actor: actor)
      |> Ash.update(actor: actor)

    assert :ok = AddonRolloutCoordinator.cancel(rollout.id, actor: actor)

    index_active = [:pending, :waiting_health, :healthy_soak, :succeeded, :rollback_pending]

    for target <- list_rollout_targets(rollout.id, actor) do
      refute target.state in index_active
    end

    # The point of terminalizing them: the source can roll out again.
    assert {:ok, _next} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: DateTime.shift(fixture.started_at, minute: 2),
               trigger: :manual
             )
  end

  # Operators should never have to write a target query that routes around an
  # agent the system can already see is not there. A non-reporting agent is
  # excluded automatically, exactly like one that advertises it cannot host
  # native add-ons.
  test "an agent that is not reporting is excluded rather than blocking the rollout" do
    actor = SystemActor.system(:addon_rollout_unavailable_excluded_test)
    fixture = profile_rollout_fixture(actor)

    # :register_connected always stamps last_seen_time with now, so age the agent
    # through the real lifecycle action instead. :mark_unavailable moves
    # :connected -> :unavailable, which is the state a retired-but-still-enrolled
    # agent actually sits in, and is what agent_available?/3 reads.
    {:ok, _} =
      fixture.agents
      |> Map.fetch!(fixture.dead_uid)
      |> Ash.Changeset.for_update(:mark_unavailable, %{reason: "test"}, actor: actor)
      |> Ash.update(actor: actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    targets = list_rollout_targets(rollout.id, actor)
    dead = Enum.find(targets, &(&1.agent_uid == fixture.dead_uid))
    live = Enum.find(targets, &(&1.agent_uid == fixture.live_uid))

    assert dead.classification == :unavailable
    assert dead.state == :excluded
    assert dead.reason_code == "agent_unavailable_or_stale"
    assert live.classification == :eligible
    assert live.state in [:pending, :waiting_health]
  end

  test "a rollout is not created when no target is eligible" do
    actor = SystemActor.system(:addon_rollout_no_eligible_test)
    fixture = profile_rollout_fixture(actor)

    for uid <- [fixture.live_uid, fixture.dead_uid] do
      {:ok, _} =
        fixture.agents
        |> Map.fetch!(uid)
        |> Ash.Changeset.for_update(:mark_unavailable, %{reason: "test"}, actor: actor)
        |> Ash.update(actor: actor)
    end

    # Promoting here would advance the source to a version no agent has run.
    assert {:error, :no_eligible_targets} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )
  end

  test "an install failure reported on the agent addons config section fails the canary immediately and records target.error" do
    actor = SystemActor.system(:addon_rollout_install_failed_test)
    fixture = rollout_fixture(actor)

    report_status(fixture, fixture.current.version, "running", true, fixture.started_at, actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)

    reason =
      "one or more add-on assignments failed permanently: #{fixture.addon_id}: " <>
        "locate agent updater for systemd install: release updater does not support required flag: --addon-version"

    assert :ok =
             AgentGatewaySync.record_config_section_statuses(
               fixture.agent_uid,
               %{
                 section_statuses: [
                   %{
                     "section" => "addons",
                     "disposition" => "permanent_failure",
                     "error" => reason,
                     "since" => DateTime.to_iso8601(failed_at)
                   }
                 ]
               }
             )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    paused = get_rollout(rollout.id, actor)
    target = get_rollout_target(rollout.id, actor)

    assert paused.state == :paused
    assert paused.blocked_reason == "candidate_install_failed"
    assert paused.error =~ "release updater does not support required flag: --addon-version"
    assert target.state == :rollback_pending
    assert target.reason_code == "candidate_install_failed"
    assert target.error =~ "release updater does not support required flag: --addon-version"
  end

  test "an addons section failure naming a different add-on whose id contains the candidate id does not fail the canary" do
    actor = SystemActor.system(:addon_rollout_other_addon_section_test)
    fixture = rollout_fixture(actor)

    report_status(fixture, fixture.current.version, "running", true, fixture.started_at, actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)

    reason =
      "one or more add-on assignments failed permanently: scanner-#{fixture.addon_id}: " <>
        "stage addon artifact: sha256 mismatch"

    assert :ok =
             AgentGatewaySync.record_config_section_statuses(
               fixture.agent_uid,
               %{
                 section_statuses: [
                   %{
                     "section" => "addons",
                     "disposition" => "permanent_failure",
                     "error" => reason,
                     "since" => DateTime.to_iso8601(failed_at)
                   }
                 ]
               }
             )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    current = get_rollout(rollout.id, actor)
    target = get_rollout_target(rollout.id, actor)

    refute current.blocked_reason == "candidate_install_failed"
    refute target.reason_code == "candidate_install_failed"
    refute (target.error || "") =~ "sha256 mismatch"
  end

  test "an apply failure reported on AddonStatus while the previous version keeps running fails the canary immediately" do
    actor = SystemActor.system(:addon_rollout_status_apply_failed_test)
    fixture = rollout_fixture(actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.assignment, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)

    {:ok, _} =
      AddonStatus
      |> Ash.Changeset.for_create(
        :report,
        %{
          agent_uid: fixture.agent_uid,
          addon_id: fixture.addon_id,
          state: "running",
          active: true,
          version: fixture.current.version,
          desired_version: fixture.candidate.version,
          apply_error: "stage addon artifact: sha256 mismatch",
          apply_disposition: "permanent_failure",
          apply_observed_at: failed_at,
          reported_at: failed_at
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    paused = get_rollout(rollout.id, actor)
    target = get_rollout_target(rollout.id, actor)

    assert paused.state == :paused
    assert paused.blocked_reason == "candidate_install_failed"
    assert paused.error == "stage addon artifact: sha256 mismatch"
    assert target.state == :rollback_pending
    assert target.reason_code == "candidate_install_failed"
    assert target.error == "stage addon artifact: sha256 mismatch"
  end

  test "a paused profile rollout rotates past a failed canary to another eligible agent on reconcile" do
    actor = SystemActor.system(:addon_rollout_canary_rotation_test)
    fixture = overlay_profile_fixture(actor)
    rollout = start_overlay_rollout(fixture, actor)

    failed_at = DateTime.shift(fixture.started_at, second: 1)

    report_status(
      %{addon_id: fixture.addon_id, agent_uid: fixture.canary_uid},
      fixture.candidate.version,
      "unhealthy",
      false,
      failed_at,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)
    assert get_rollout(rollout.id, actor).state == :paused

    recovered_at = DateTime.shift(fixture.started_at, second: 2)

    report_status(
      %{addon_id: fixture.addon_id, agent_uid: fixture.canary_uid},
      fixture.current.version,
      "running",
      true,
      recovered_at,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: recovered_at)

    rotate_at = DateTime.shift(fixture.started_at, minute: 2)
    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor, now: rotate_at)

    resumed = get_rollout(rollout.id, actor)
    assert resumed.state == :running

    targets = Map.new(list_rollout_targets(rollout.id, actor), &{&1.agent_uid, &1})
    assert targets[fixture.canary_uid].state == :excluded
    assert targets[fixture.peer_uid].state == :waiting_health
  end

  test "a failed rollout clears rollout_package_id overrides on targets that had already succeeded" do
    actor = SystemActor.system(:addon_rollout_failed_clears_succeeded_override_test)
    fixture = profile_rollout_fixture(actor)

    {:ok, profile} =
      fixture.profile
      |> Ash.Changeset.for_update(
        :update,
        %{
          rollout_policy: %{
            "canary_size" => 2,
            "batch_size" => 2,
            "max_parallel" => 2,
            "soak_seconds" => 0,
            "health_timeout_seconds" => 60,
            "tolerated_failures" => 0
          }
        }
      )
      |> Ash.update(actor: actor)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    step1 = DateTime.shift(fixture.started_at, second: 1)
    report_status_for(fixture.addon_id, fixture.live_uid, fixture.candidate.version, step1, actor)

    report_status(
      %{addon_id: fixture.addon_id, agent_uid: fixture.dead_uid},
      fixture.candidate.version,
      "unhealthy",
      false,
      step1,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: step1)
    assert get_rollout(rollout.id, actor).state == :paused

    step2 = DateTime.shift(fixture.started_at, second: 2)

    report_status(
      %{addon_id: fixture.addon_id, agent_uid: fixture.dead_uid},
      fixture.current.version,
      "running",
      true,
      step2,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: step2)
    assert :ok = AddonRolloutCoordinator.resume(rollout.id, actor: actor, now: step2)
    assert get_rollout(rollout.id, actor).state == :failed

    for assignment <- profile_assignments(fixture.profile.id, actor) do
      assert is_nil(assignment.rollout_package_id),
             "assignment #{assignment.agent_uid} retained rollout_package_id after rollout failed"

      assert is_nil(assignment.rollout_id),
             "assignment #{assignment.agent_uid} retained rollout_id after rollout failed"
    end
  end

  test "resuming a rollout skips a queued agent that can no longer install the candidate" do
    actor = SystemActor.system(:addon_rollout_resume_reclassify_test)
    fixture = updater_profile_fixture(actor, ["a", "b", "c"])
    [canary_uid, outdated_uid, peer_uid] = fixture.agent_uids

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor, now: fixture.started_at)

    # Both queued agents were eligible when the rollout was created. One has
    # since reported that its updater cannot install a systemd add-on.
    report_capabilities(fixture, outdated_uid, ["addon.systemd.updater.unavailable"], actor)

    healthy_at = DateTime.shift(fixture.started_at, second: 5)

    report_status(
      %{addon_id: fixture.addon_id, agent_uid: canary_uid},
      fixture.candidate.version,
      "running",
      true,
      healthy_at,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: healthy_at)
    assert :ok = AddonRolloutCoordinator.resume(rollout.id, actor: actor, now: healthy_at)

    targets = Map.new(list_rollout_targets(rollout.id, actor), &{&1.agent_uid, &1})

    assert targets[outdated_uid].state == :excluded
    assert targets[outdated_uid].classification == :incompatible
    assert targets[outdated_uid].reason_code == "agent_updater_outdated"
    assert is_nil(targets[outdated_uid].override_applied_at)
    assert is_nil(updater_member(fixture, outdated_uid, actor).rollout_package_id)

    assert targets[peer_uid].state == :waiting_health
    assert updater_member(fixture, peer_uid, actor).rollout_package_id == fixture.candidate.id

    assert targets[canary_uid].state == :succeeded
    assert get_rollout(rollout.id, actor).state == :running
  end

  test "an install failure on an agent that cannot install the candidate skips the agent instead of pausing" do
    actor = SystemActor.system(:addon_rollout_host_failure_test)
    fixture = updater_profile_fixture(actor, ["a", "b"])
    [canary_uid, peer_uid] = fixture.agent_uids

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)
    error = report_updater_install_failure(fixture, canary_uid, failed_at, actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    running = get_rollout(rollout.id, actor)
    assert running.state == :running
    assert is_nil(running.blocked_reason)

    targets = Map.new(list_rollout_targets(rollout.id, actor), &{&1.agent_uid, &1})

    assert targets[canary_uid].state == :excluded
    assert targets[canary_uid].classification == :incompatible
    assert targets[canary_uid].reason_code == "agent_updater_outdated"
    assert targets[canary_uid].error == error
    assert is_nil(updater_member(fixture, canary_uid, actor).rollout_package_id)

    assert targets[peer_uid].state == :waiting_health
  end

  test "a rollout no agent can run ends canceled, and a later rollout takes an agent once it is upgraded" do
    actor = SystemActor.system(:addon_rollout_no_launchable_target_test)
    fixture = updater_profile_fixture(actor, ["a", "b"])
    [canary_uid, peer_uid] = fixture.agent_uids

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)
    report_updater_install_failure(fixture, canary_uid, failed_at, actor)
    report_capabilities(fixture, peer_uid, ["addon.systemd.updater.unavailable"], actor)

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    canceled = get_rollout(rollout.id, actor)
    assert canceled.state == :canceled
    assert canceled.blocked_reason == "no_eligible_targets"
    assert get_profile(fixture.profile.id, actor).addon_package_id == fixture.current.id

    for target <- list_rollout_targets(rollout.id, actor) do
      assert target.state == :excluded
      assert target.reason_code == "agent_updater_outdated"
    end

    for member <- profile_assignments(fixture.profile.id, actor) do
      assert is_nil(member.rollout_package_id)
    end

    # The host package is upgraded on one agent, which then reports a usable updater.
    report_capabilities(fixture, peer_uid, ["addon.systemd.updater"], actor)
    restarted_at = DateTime.shift(failed_at, second: 30)

    assert {:ok, next} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: restarted_at,
               trigger: :manual
             )

    next_targets = Map.new(list_rollout_targets(next.id, actor), &{&1.agent_uid, &1})

    assert next_targets[peer_uid].classification == :eligible
    assert next_targets[peer_uid].state == :waiting_health
    assert next_targets[canary_uid].state == :excluded
    assert next_targets[canary_uid].reason_code == "agent_updater_outdated"
  end

  # Agents older than the updater capability reported only the install failure, so
  # the coordinator of the time counted it against the candidate and rolled the
  # target back. With no queued agent left to rotate to, the rollout stayed paused
  # for good and held the profile on its previous package -- which an upgraded
  # updater then refuses outright. Once the host package is upgraded, the failure
  # is shown to have been the host's.
  test "a paused rollout whose only failure was the host's outdated updater gives way to a new rollout" do
    actor = SystemActor.system(:addon_rollout_paused_host_failure_test)
    fixture = updater_profile_fixture(actor, ["a"])
    [agent_uid] = fixture.agent_uids
    rollout = pause_after_install_failure(fixture, agent_uid, updater_flag_error(fixture), actor)

    # The host package is upgraded; the agent now reports a usable updater.
    report_capabilities(fixture, agent_uid, ["addon.systemd.updater"], actor)

    reconcile_at = DateTime.shift(fixture.started_at, minute: 2)
    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor, now: reconcile_at)

    ended = get_rollout(rollout.id, actor)
    assert ended.state == :canceled
    assert ended.blocked_reason == "no_eligible_targets"

    [target] = list_rollout_targets(rollout.id, actor)
    assert target.state == :excluded
    assert target.reason_code == "agent_updater_outdated"
    assert target.error == updater_flag_error(fixture)

    assert {:ok, _stats} =
             AddonRolloutCoordinator.reconcile(
               actor: actor,
               now: DateTime.shift(reconcile_at, second: 30)
             )

    assert [next] =
             AddonRollout
             |> Ash.Query.for_read(:read)
             |> Ash.Query.filter(source_id == ^fixture.profile.id and id != ^rollout.id)
             |> Ash.read!(actor: actor)

    assert next.candidate_package_id == fixture.candidate.id

    assert [%{agent_uid: ^agent_uid, state: :waiting_health}] =
             list_rollout_targets(next.id, actor)
  end

  # The negative control: a target that rolled back because the candidate itself
  # failed keeps the rollout paused for an operator, though its agent can still
  # install the add-on.
  test "a paused rollout whose only failure was the candidate's stays paused" do
    actor = SystemActor.system(:addon_rollout_paused_candidate_failure_test)
    fixture = updater_profile_fixture(actor, ["a"])
    [agent_uid] = fixture.agent_uids
    report_capabilities(fixture, agent_uid, ["addon.systemd.updater"], actor)

    error =
      "one or more add-on assignments failed permanently: #{fixture.addon_id}: " <>
        "agent-updater systemd install failed: exit status 78: artifact signature is invalid"

    rollout = pause_after_install_failure(fixture, agent_uid, error, actor)

    reconcile_at = DateTime.shift(fixture.started_at, minute: 2)
    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor, now: reconcile_at)

    assert get_rollout(rollout.id, actor).state == :paused
    assert [%{state: :rolled_back}] = list_rollout_targets(rollout.id, actor)
  end

  # Rollbacks settle one agent at a time. A rollout judged while one target is
  # still rolling back would resume, and that rollback completing on the running
  # rollout would fail the candidate without the host-failure rule seeing it.
  test "a paused rollout is not released while a host failure is still rolling back" do
    actor = SystemActor.system(:addon_rollout_paused_pending_rollback_test)
    fixture = updater_profile_fixture(actor, ["a", "b"])
    [first_uid, second_uid] = fixture.agent_uids
    error = updater_flag_error(fixture)

    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual,
               policy: %{
                 "canary_size" => 2,
                 "batch_size" => 2,
                 "max_parallel" => 2,
                 "soak_seconds" => 0,
                 "health_timeout_seconds" => 60,
                 "tolerated_failures" => 0
               }
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)
    record_addons_section_failure(first_uid, error, failed_at)
    record_addons_section_failure(second_uid, error, failed_at)
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    first_recovered_at = DateTime.shift(failed_at, second: 5)
    report_recovered(fixture, first_uid, first_recovered_at, actor)

    assert :ok =
             AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: first_recovered_at)

    targets = Map.new(list_rollout_targets(rollout.id, actor), &{&1.agent_uid, &1})
    assert get_rollout(rollout.id, actor).state == :paused
    assert targets[first_uid].state == :rolled_back
    assert targets[second_uid].state == :rollback_pending

    reconcile_at = DateTime.shift(first_recovered_at, second: 5)
    assert {:ok, _stats} = AddonRolloutCoordinator.reconcile(actor: actor, now: reconcile_at)

    paused = get_rollout(rollout.id, actor)
    assert paused.state == :paused
    assert paused.blocked_reason == "candidate_install_failed"

    targets = Map.new(list_rollout_targets(rollout.id, actor), &{&1.agent_uid, &1})
    assert targets[first_uid].state == :excluded
    assert targets[first_uid].reason_code == "agent_updater_outdated"
    assert targets[first_uid].error == error
    assert targets[second_uid].state == :rollback_pending

    second_recovered_at = DateTime.shift(reconcile_at, second: 5)
    report_recovered(fixture, second_uid, second_recovered_at, actor)

    for offset <- [5, 10] do
      assert {:ok, _stats} =
               AddonRolloutCoordinator.reconcile(
                 actor: actor,
                 now: DateTime.shift(second_recovered_at, second: offset)
               )
    end

    ended = get_rollout(rollout.id, actor)
    assert ended.state == :canceled
    assert ended.blocked_reason == "no_eligible_targets"

    for target <- list_rollout_targets(rollout.id, actor) do
      assert target.state == :excluded
      assert target.reason_code == "agent_updater_outdated"
    end
  end

  defp report_recovered(fixture, agent_uid, recovered_at, actor) do
    report_status(
      %{addon_id: fixture.addon_id, agent_uid: agent_uid},
      fixture.current.version,
      "running",
      true,
      recovered_at,
      actor
    )
  end

  # Starts the profile's rollout, fails its single target with `error` on the
  # addons config section and recovers the previous version, leaving the rollout
  # paused with that target rolled back.
  defp pause_after_install_failure(fixture, agent_uid, error, actor) do
    assert {:ok, rollout} =
             AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
               actor: actor,
               now: fixture.started_at,
               trigger: :manual
             )

    failed_at = DateTime.shift(fixture.started_at, second: 5)
    record_addons_section_failure(agent_uid, error, failed_at)
    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: failed_at)

    recovered_at = DateTime.shift(failed_at, second: 5)

    report_status(
      %{addon_id: fixture.addon_id, agent_uid: agent_uid},
      fixture.current.version,
      "running",
      true,
      recovered_at,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: recovered_at)

    paused = get_rollout(rollout.id, actor)
    assert paused.state == :paused
    assert paused.blocked_reason == "candidate_install_failed"
    assert [%{state: :rolled_back}] = list_rollout_targets(rollout.id, actor)
    paused
  end

  # A profile whose package is systemd-supervised, with one bare-metal agent per
  # suffix. Agent uids sort in suffix order, so the first is the canary.
  defp updater_profile_fixture(actor, suffixes) do
    unique = System.unique_integer([:positive])
    addon_id = "rollout-updater-#{unique}"
    current = approved_package(addon_id, "1.0.0", actor, [], %{supervision: :systemd_service})
    candidate = approved_package(addon_id, "1.1.0", actor, [], %{supervision: :systemd_service})

    {:ok, profile} =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Rollout updater profile #{unique}",
          addon_package_id: current.id,
          target_query: "in:agents",
          rollout_policy: %{
            "canary_size" => 1,
            "batch_size" => 2,
            "max_parallel" => 2,
            "soak_seconds" => 0,
            "health_timeout_seconds" => 60,
            "tolerated_failures" => 0
          }
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    agents =
      Map.new(suffixes, fn suffix ->
        uid = "rollout-updater-#{suffix}-#{unique}"

        {:ok, agent} =
          Agent
          |> Ash.Changeset.for_create(
            :register_connected,
            %{
              uid: uid,
              name: "Rollout updater test agent #{uid}",
              version: "1.4.23",
              capabilities: ["addon.systemd.updater"],
              host: "192.0.2.10",
              port: 50_051,
              metadata: %{"os" => "linux", "arch" => "amd64"}
            },
            actor: actor
          )
          |> Ash.create(actor: actor)

        {:ok, _assignment} =
          AddonAssignment
          |> Ash.Changeset.for_create(
            :create,
            %{
              agent_uid: uid,
              addon_package_id: current.id,
              source: :profile,
              source_key: "#{profile.id}:#{uid}",
              addon_profile_id: profile.id
            },
            actor: actor
          )
          |> Ash.create(actor: actor)

        {uid, agent}
      end)

    %{
      addon_id: addon_id,
      agent_uids: agents |> Map.keys() |> Enum.sort(),
      agents: agents,
      profile: profile,
      current: current,
      candidate: candidate,
      started_at: DateTime.utc_now()
    }
  end

  defp report_capabilities(fixture, agent_uid, capabilities, actor) do
    {:ok, _agent} =
      fixture.agents
      |> Map.fetch!(agent_uid)
      |> Ash.Changeset.for_update(:heartbeat, %{capabilities: capabilities}, actor: actor)
      |> Ash.update(actor: actor)
  end

  # What an agent with an outdated package-installed updater reports after it is
  # sent a systemd add-on: the capability, and the install failure on its addons
  # config section.
  defp report_updater_install_failure(fixture, agent_uid, failed_at, actor) do
    report_capabilities(fixture, agent_uid, ["addon.systemd.updater.unavailable"], actor)
    record_addons_section_failure(agent_uid, updater_flag_error(fixture), failed_at)
  end

  defp updater_flag_error(fixture) do
    "one or more add-on assignments failed permanently: #{fixture.addon_id}: " <>
      "locate agent updater for systemd install: release updater does not support required flag: --addon-version"
  end

  defp record_addons_section_failure(agent_uid, error, failed_at) do
    assert :ok =
             AgentGatewaySync.record_config_section_statuses(agent_uid, %{
               section_statuses: [
                 %{
                   "section" => "addons",
                   "disposition" => "permanent_failure",
                   "error" => error,
                   "since" => DateTime.to_iso8601(failed_at)
                 }
               ]
             })

    error
  end

  defp updater_member(fixture, agent_uid, actor) do
    fixture.profile.id
    |> profile_assignments(actor)
    |> Enum.find(&(&1.agent_uid == agent_uid))
  end

  defp profile_rollout_fixture(actor) do
    unique = System.unique_integer([:positive])
    addon_id = "rollout-profile-#{unique}"
    live_uid = "rollout-profile-live-#{unique}"
    dead_uid = "rollout-profile-dead-#{unique}"
    current = approved_package(addon_id, "1.0.0", actor)
    candidate = approved_package(addon_id, "1.1.0", actor)

    agents =
      Map.new([live_uid, dead_uid], fn uid ->
        {:ok, agent} =
          Agent
          |> Ash.Changeset.for_create(
            :register_connected,
            %{
              uid: uid,
              name: "Rollout profile test agent #{uid}",
              version: "1.4.23",
              capabilities: [],
              host: "127.0.0.1",
              port: 50_051,
              metadata: %{"os" => "linux", "arch" => "amd64"}
            },
            actor: actor
          )
          |> Ash.create(actor: actor)

        {uid, agent}
      end)

    {:ok, profile} =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Rollout profile #{unique}",
          addon_package_id: current.id,
          target_query: "in:agents"
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    for uid <- [live_uid, dead_uid] do
      {:ok, _assignment} =
        AddonAssignment
        |> Ash.Changeset.for_create(
          :create,
          %{
            agent_uid: uid,
            addon_package_id: current.id,
            source: :profile,
            source_key: "#{profile.id}:#{uid}",
            addon_profile_id: profile.id,
            rollout_policy: %{
              "canary_size" => 2,
              "batch_size" => 2,
              "max_parallel" => 2,
              "soak_seconds" => 0,
              "health_timeout_seconds" => 60,
              "tolerated_failures" => 0
            }
          },
          actor: actor
        )
        |> Ash.create(actor: actor)
    end

    %{
      addon_id: addon_id,
      live_uid: live_uid,
      dead_uid: dead_uid,
      agents: agents,
      profile: profile,
      current: current,
      candidate: candidate,
      started_at: DateTime.utc_now()
    }
  end

  defp report_status_for(addon_id, agent_uid, version, reported_at, actor) do
    {:ok, status} =
      AddonStatus
      |> Ash.Changeset.for_create(
        :report,
        %{
          agent_uid: agent_uid,
          addon_id: addon_id,
          state: "running",
          active: true,
          version: version,
          reported_at: reported_at
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    status
  end

  defp list_rollout_targets(rollout_id, actor) do
    AddonRolloutTarget
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(rollout_id == ^rollout_id)
    |> Ash.read!(actor: actor)
  end

  defp rollout_fixture(actor) do
    unique = System.unique_integer([:positive])
    addon_id = "rollout-state-#{unique}"
    agent_uid = "rollout-state-agent-#{unique}"
    started_at = DateTime.utc_now()
    current = approved_package(addon_id, "1.0.0", actor)
    candidate = approved_package(addon_id, "1.1.0", actor)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(
        :register_connected,
        %{
          uid: agent_uid,
          name: "Rollout state test agent",
          version: "1.4.23",
          capabilities: [],
          host: "127.0.0.1",
          port: 50_051,
          metadata: %{"os" => "linux", "arch" => "amd64"}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, assignment} =
      AddonAssignment
      |> Ash.Changeset.for_create(
        :create,
        %{
          agent_uid: agent_uid,
          addon_package_id: current.id,
          rollout_policy: %{
            "canary_size" => 1,
            "batch_size" => 1,
            "max_parallel" => 1,
            "soak_seconds" => 0,
            "health_timeout_seconds" => 60,
            "tolerated_failures" => 0
          }
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    %{
      addon_id: addon_id,
      agent_uid: agent_uid,
      assignment: assignment,
      current: current,
      candidate: candidate,
      started_at: started_at
    }
  end

  defp report_status(fixture, version, state, active, reported_at, actor) do
    {:ok, status} =
      AddonStatus
      |> Ash.Changeset.for_create(
        :report,
        %{
          agent_uid: fixture.agent_uid,
          addon_id: fixture.addon_id,
          state: state,
          active: active,
          version: version,
          degradation_reason: if(state == "unhealthy", do: "test_failure"),
          reported_at: reported_at
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    status
  end

  defp approved_package(addon_id, version, actor, approved_capabilities \\ [], attrs \\ %{}) do
    package = staged_package(addon_id, version, actor, attrs)

    {:ok, package} =
      package
      |> Ash.Changeset.for_update(
        :approve,
        %{
          approved_capabilities: approved_capabilities,
          approved_by: "system:addon_rollout_db_test"
        },
        actor: actor
      )
      |> Ash.update(actor: actor)

    package
  end

  defp staged_package(addon_id, version, actor, attrs \\ %{}) do
    {:ok, package} =
      AddonPackage
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            addon_id: addon_id,
            version: version,
            name: "Rollout DB package #{version}",
            source_type: :first_party,
            source_oci_ref: "registry.example/#{addon_id}:#{version}",
            source_oci_digest: "sha256:#{version}",
            verification_status: "verified",
            artifacts: %{
              "linux/amd64" => %{
                "object_key" => "addons/#{addon_id}/#{version}",
                "sha256" => "artifact-#{version}"
              }
            },
            requires: %{"platforms" => ["linux"]},
            config_schema: %{"type" => "object"}
          },
          attrs
        ),
        actor: actor
      )
      |> Ash.create(actor: actor)

    package
  end

  defp get_assignment(id, actor) do
    AddonAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one!(actor: actor)
  end

  defp get_profile(id, actor) do
    AddonProfile
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one!(actor: actor)
  end

  defp profile_assignments(profile_id, actor) do
    AddonAssignment
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(addon_profile_id == ^profile_id)
    |> Ash.read!(actor: actor)
  end

  defp candidate_rollouts(candidate_id, actor) do
    AddonRollout
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(candidate_package_id == ^candidate_id)
    |> Ash.read!(actor: actor)
  end

  defp get_rollout(id, actor) do
    AddonRollout
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one!(actor: actor)
  end

  defp get_rollout_target(rollout_id, actor) do
    AddonRolloutTarget
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(rollout_id == ^rollout_id)
    |> Ash.read_one!(actor: actor)
  end

  # The profile reconciler keeps writing a profile's members while a rollout
  # holds them. It may change what the profile owns (params, membership), but a
  # member's rollout override belongs to the rollout: reconciliation must never
  # overwrite or drop it, and must never resurrect one the rollout has released.
  test "profile reconciliation during a paused rollout keeps the canary override" do
    actor = SystemActor.system(:addon_rollout_overlay_paused_test)
    fixture = overlay_profile_fixture(actor)
    rollout = start_overlay_rollout(fixture, actor)

    assert :ok = AddonRolloutCoordinator.pause(rollout.id, actor: actor)
    edit_overlay_profile_params(fixture, actor)

    # Both members are rewritten with the edited params...
    reconcile_overlay_profile(fixture, [fixture.canary_uid, fixture.peer_uid], actor)

    canary = overlay_member(fixture, fixture.canary_uid, actor)
    assert canary.params["overlay_note"] == "edited"
    assert_overlay_override(canary, rollout, fixture)
    assert_overlay_stable(overlay_member(fixture, fixture.peer_uid, actor), fixture.current)

    # ...and a canary that drops out of the target query stays held by the
    # rollout rather than being disabled under it.
    reconcile_overlay_profile(fixture, [fixture.peer_uid], actor)

    assert_overlay_override(overlay_member(fixture, fixture.canary_uid, actor), rollout, fixture)
    assert get_rollout(rollout.id, actor).state == :paused
  end

  test "profile reconciliation after a rolled-back rollout keeps the previous package" do
    actor = SystemActor.system(:addon_rollout_overlay_rolled_back_test)
    fixture = overlay_profile_fixture(actor)
    rollout = start_overlay_rollout(fixture, actor)

    assert :ok =
             AddonRolloutCoordinator.rollback(rollout.id,
               actor: actor,
               now: DateTime.shift(fixture.started_at, second: 1)
             )

    recovered_at = DateTime.shift(fixture.started_at, second: 2)

    report_status_for(
      fixture.addon_id,
      fixture.canary_uid,
      fixture.current.version,
      recovered_at,
      actor
    )

    assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: recovered_at)
    assert get_rollout(rollout.id, actor).state == :rolled_back

    edit_overlay_profile_params(fixture, actor)
    reconcile_overlay_profile(fixture, [fixture.canary_uid, fixture.peer_uid], actor)

    for uid <- [fixture.canary_uid, fixture.peer_uid] do
      member = overlay_member(fixture, uid, actor)
      assert member.params["overlay_note"] == "edited"
      assert_overlay_stable(member, fixture.current)
    end
  end

  test "profile reconciliation after a completed rollout keeps the promoted package" do
    actor = SystemActor.system(:addon_rollout_overlay_completed_test)
    fixture = overlay_profile_fixture(actor)
    rollout = start_overlay_rollout(fixture, actor)

    # Canary first, then the peer's batch.
    for {uid, offset} <- [{fixture.canary_uid, 1}, {fixture.peer_uid, 2}] do
      observed_at = DateTime.shift(fixture.started_at, second: offset)
      report_status_for(fixture.addon_id, uid, fixture.candidate.version, observed_at, actor)
      assert :ok = AddonRolloutCoordinator.advance(rollout.id, actor: actor, now: observed_at)
    end

    assert get_rollout(rollout.id, actor).state == :completed
    assert get_profile(fixture.profile.id, actor).addon_package_id == fixture.candidate.id

    edit_overlay_profile_params(fixture, actor)
    reconcile_overlay_profile(fixture, [fixture.canary_uid, fixture.peer_uid], actor)

    for uid <- [fixture.canary_uid, fixture.peer_uid] do
      member = overlay_member(fixture, uid, actor)
      assert member.params["overlay_note"] == "edited"
      assert_overlay_stable(member, fixture.candidate)
    end
  end

  defmodule OverlayTargets do
    @moduledoc false

    # Stands in for the profile's SRQL target query so each reconcile names the
    # agents it matches.
    def serving(agent_uids) do
      Process.put(__MODULE__, agent_uids)
      __MODULE__
    end

    def query_page(_query, _opts) do
      rows = __MODULE__ |> Process.get() |> Enum.map(&%{"uid" => &1})
      {:ok, %{rows: rows, next_cursor: nil}}
    end
  end

  # Members are materialized by the profile reconciler itself, so later
  # reconciles address the same rows instead of treating them as foreign.
  defp overlay_profile_fixture(actor) do
    unique = System.unique_integer([:positive])
    addon_id = "rollout-overlay-#{unique}"
    canary_uid = "rollout-overlay-a-#{unique}"
    peer_uid = "rollout-overlay-b-#{unique}"
    current = approved_package(addon_id, "1.0.0", actor)
    candidate = approved_package(addon_id, "1.1.0", actor)

    for uid <- [canary_uid, peer_uid] do
      {:ok, _agent} =
        Agent
        |> Ash.Changeset.for_create(
          :register_connected,
          %{
            uid: uid,
            name: "Rollout overlay test agent #{uid}",
            version: "1.4.23",
            capabilities: [],
            host: "127.0.0.1",
            port: 50_051,
            metadata: %{"os" => "linux", "arch" => "amd64"}
          },
          actor: actor
        )
        |> Ash.create(actor: actor)
    end

    {:ok, profile} =
      AddonProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Rollout overlay profile #{unique}",
          addon_package_id: current.id,
          target_query: "in:agents",
          rollout_policy: %{
            "canary_size" => 1,
            "batch_size" => 1,
            "max_parallel" => 1,
            "soak_seconds" => 0,
            "health_timeout_seconds" => 60,
            "tolerated_failures" => 0
          }
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    fixture = %{
      addon_id: addon_id,
      canary_uid: canary_uid,
      peer_uid: peer_uid,
      profile: profile,
      current: current,
      candidate: candidate,
      started_at: DateTime.utc_now()
    }

    reconcile_overlay_profile(fixture, [canary_uid, peer_uid], actor)
    fixture
  end

  defp start_overlay_rollout(fixture, actor) do
    {:ok, rollout} =
      AddonRolloutCoordinator.start(fixture.profile, fixture.candidate,
        actor: actor,
        now: fixture.started_at,
        trigger: :manual
      )

    # The canary batch holds only the first agent; the peer waits its turn.
    assert_overlay_override(overlay_member(fixture, fixture.canary_uid, actor), rollout, fixture)
    assert_overlay_stable(overlay_member(fixture, fixture.peer_uid, actor), fixture.current)
    rollout
  end

  defp edit_overlay_profile_params(fixture, actor) do
    {:ok, _} =
      fixture.profile.id
      |> get_profile(actor)
      |> Ash.Changeset.for_update(:update, %{params: %{"overlay_note" => "edited"}})
      |> Ash.update(actor: actor)
  end

  defp reconcile_overlay_profile(fixture, agent_uids, actor) do
    assert {:ok, _summary} =
             AddonProfileOps.reconcile_by_id(fixture.profile.id,
               actor: actor,
               runner: OverlayTargets.serving(agent_uids)
             )
  end

  defp overlay_member(fixture, agent_uid, actor) do
    fixture.profile.id
    |> profile_assignments(actor)
    |> Enum.filter(&(&1.agent_uid == agent_uid))
    |> case do
      [member] -> member
      members -> flunk("expected one profile member for #{agent_uid}, got #{length(members)}")
    end
  end

  defp assert_overlay_override(member, rollout, fixture) do
    assert member.enabled
    assert member.addon_package_id == fixture.current.id
    assert member.rollout_package_id == fixture.candidate.id
    assert member.rollout_id == rollout.id
  end

  defp assert_overlay_stable(member, package) do
    assert member.enabled
    assert member.addon_package_id == package.id
    assert is_nil(member.rollout_package_id)
    assert is_nil(member.rollout_id)
  end
end
