defmodule ServiceRadar.Automation.Ansible.SecureExecutionLifecycleDbTest do
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias Ecto.Adapters.SQL
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AutomationExecution
  alias ServiceRadar.Automation.Ansible.AutomationExecutionTarget
  alias ServiceRadar.Automation.Ansible.AutomationOperation
  alias ServiceRadar.Automation.Ansible.AutomationSecureExecutionCommandAttempt, as: Attempt
  alias ServiceRadar.Automation.Ansible.AutomationTargetHold
  alias ServiceRadar.Automation.Ansible.HardenedRunLauncher.AshActions
  alias ServiceRadar.Automation.Ansible.SecureExecutionAuthorityContraction, as: Contraction
  alias ServiceRadar.Automation.Ansible.SecureExecutionCommandContract, as: Contract
  alias ServiceRadar.Automation.Ansible.SecureExecutionCommandDispatcher, as: Dispatcher
  alias ServiceRadar.Automation.Ansible.SecureExecutionCommandRecovery, as: Recovery
  alias ServiceRadar.Automation.Ansible.SecureExecutionLifecycle
  alias ServiceRadar.Automation.Ansible.WeeklyDelegation
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  @moduletag :integration
  @actor SystemActor.system(:secure_execution_lifecycle_db_test)

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "durable attempt claims exactly once and enforces one active stage" do
    fixture = fixture(:dispatching)
    now = DateTime.utc_now()
    attrs = launch_attrs(fixture, now)
    assert {:ok, attempt} = Attempt.create_planned(attrs, actor: @actor)

    claims =
      [Ash.UUID.generate(), Ash.UUID.generate()]
      |> Task.async_stream(
        fn token ->
          Attempt.claim_dispatch(
            attempt,
            %{
              lease_token: token,
              lease_expires_at: DateTime.shift(now, second: 15),
              now: now
            },
            actor: @actor
          )
        end,
        ordered: false,
        timeout: 10_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(claims, &match?({:ok, %Attempt{state: :dispatching}}, &1)) == 1
    assert Enum.count(claims, &match?({:error, _reason}, &1)) == 1

    duplicate =
      attrs
      |> Map.put(:attempt, 2)
      |> Map.put(:command_id, Ash.UUID.generate())

    assert {:error, _reason} = Attempt.create_planned(duplicate, actor: @actor)
    assert {:ok, stored} = Attempt.get_by_command_id(attempt.command_id, actor: @actor)
    assert stored.state == :dispatching
  end

  test "fail-closed mutation state, target outcome, and hold commit atomically without secrets" do
    fixture = fixture(:running)
    secret = "Bearer durable-row-must-not-contain-this"

    assert {:ok, _result} =
             SecureExecutionLifecycle.fail_closed(
               fixture.operation,
               fixture.execution,
               [fixture.target],
               :dispatch_ambiguous,
               {:transport_failed, %{response_body: secret}}
             )

    assert {:ok, operation} = AutomationOperation.get_by_id(fixture.operation.id, actor: @actor)
    assert {:ok, execution} = AutomationExecution.get_by_id(fixture.execution.id, actor: @actor)
    assert {:ok, target} = AutomationExecutionTarget.get_by_id(fixture.target.id, actor: @actor)

    assert {:ok, hold} =
             AutomationTargetHold.get_active_for_device(fixture.device_uid, actor: @actor)

    assert operation.state == :dispatch_ambiguous
    assert execution.state == :dispatch_ambiguous
    assert target.status == :scope_mismatch
    assert hold.active
    assert hold.evidence_digest =~ ~r/\A[0-9a-f]{64}\z/
    assert hold.reason == "transport_failed"

    durable = [operation.diagnostics, execution.diagnostics, target.diagnostics, hold.diagnostics]
    refute inspect(durable) =~ secret
    assert Enum.all?(durable, &(&1["reason"] == "transport_failed"))
  end

  test "a target update failure rolls back operation, execution, and hold state" do
    fixture = fixture(:running)
    missing_target = %{fixture.target | id: Ash.UUID.generate()}

    assert {:error, _reason} =
             SecureExecutionLifecycle.fail_closed(
               fixture.operation,
               fixture.execution,
               [missing_target],
               :failed,
               :forced_target_write_failure
             )

    assert {:ok, operation} = AutomationOperation.get_by_id(fixture.operation.id, actor: @actor)
    assert {:ok, execution} = AutomationExecution.get_by_id(fixture.execution.id, actor: @actor)
    assert {:ok, target} = AutomationExecutionTarget.get_by_id(fixture.target.id, actor: @actor)

    # Active-hold reads are optional lookups (not_found_error?: false).
    assert {:ok, nil} =
             AutomationTargetHold.get_active_for_device(fixture.device_uid, actor: @actor)

    assert operation.state == :running
    assert execution.state == :running
    assert target.status == :pending
  end

  test "expired CLI plans and commandless leases fail without holds or further recovery" do
    for state <- [:planned, :dispatching] do
      fixture = fixture(:dispatching, "serviceradar_api")
      now = DateTime.utc_now()
      {:ok, plan} = Attempt.create_planned(launch_attrs(fixture, now), actor: @actor)
      attempt = if state == :planned, do: plan, else: claim_launch(plan, now)
      expired = DateTime.shift(now, minute: 2)

      assert %{attempts: 1} =
               Recovery.recover_once(
                 now: expired,
                 attempt_lister: fn _ -> {:ok, [attempt]} end
               )

      assert {:ok, %{state: :failed}} = Attempt.get_by_command_id(plan.command_id, actor: @actor)

      assert {:ok, %{state: :failed}} =
               AutomationOperation.get_by_id(plan.operation_id, actor: @actor)

      assert {:ok, %{state: :failed}} =
               AutomationExecution.get_by_id(plan.execution_id, actor: @actor)

      assert {:ok, nil} =
               AutomationTargetHold.get_active_for_device(fixture.device_uid, actor: @actor)

      assert {:ok, recoverable} = Attempt.list_recoverable(expired, actor: @actor)
      refute Enum.any?(recoverable, &(&1.id == plan.id))
    end
  end

  test "active weekly targets remain reserved across group and owner changes until completion" do
    {uuid, fixture, _, _} = weekly_launch()

    %{rows: [[playbook]]} =
      Repo.query!(
        "UPDATE platform.ansible_weekly_delegations SET state='revoked' WHERE id=$1 RETURNING playbook_id",
        [uuid]
      )

    shared = fixture.device_uid
    assert {:error, :delegation_changed} = reserve(playbook, ["sr:example-parent", shared])
    assert :ok = reserve(playbook, ["sr:example-disjoint"])
    assert :ok = reserve(Ecto.UUID.bingenerate(), [shared])

    {:ok, _} =
      AutomationOperation.record_state(fixture.operation, %{state: :succeeded}, actor: @actor)

    assert :ok = reserve(playbook, [shared])
  end

  @tag sandbox: :unboxed
  test "weekly persistence waits for the device fence before rejecting an active overlap" do
    uid = "sr:weekly-#{Ash.UUID.generate()}"
    Repo.query!("INSERT INTO platform.ocsf_devices (uid) VALUES ($1)", [uid])
    on_exit(fn -> TestSupport.delete_device_fixtures!([uid]) end)

    parent = self()
    supervisor = start_supervised!(Task.Supervisor)

    assert {:error, :released} =
             Repo.transaction(fn ->
               {uuid, fixture, _, _} = weekly_launch(uid)

               %{rows: [[playbook, backend]]} =
                 Repo.query!(
                   "SELECT playbook_id, pg_backend_pid() FROM platform.ansible_weekly_delegations WHERE id=$1",
                   [uuid]
                 )

               {id, owner} = claim_schedule(playbook)
               operation = operation_attrs(fixture.target.membership_id, "weekly:" <> id, owner)
               plan = %{operation: operation, targets: [fixture.target]}

               holder =
                 Task.Supervisor.async_nolink(supervisor, fn ->
                   hold_device_until_blocked(uid, parent, backend)
                 end)

               assert_receive :locked, 5_000
               assert {:error, :delegation_changed} = AshActions.persist_plan(plan, %{})
               assert {:ok, true} = Task.await(holder)
               Repo.rollback(:released)
             end)
  end

  defp hold_device_until_blocked(uid, parent, backend) do
    Repo.transaction(fn ->
      Repo.query!("SELECT uid FROM platform.ocsf_devices WHERE uid=$1 FOR NO KEY UPDATE", [uid])
      send(parent, :locked)

      Enum.any?(1..200, fn _ ->
        Process.sleep(10)

        Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [backend]).rows == [
          [true]
        ]
      end)
    end)
  end

  defp reserve(playbook, devices) do
    {id, owner} = claim_schedule(playbook)

    operation = %{
      id: Ash.UUID.generate(),
      request_source: "weekly:" <> id,
      initiator_principal_id: owner
    }

    WeeklyDelegation.record_operation(operation, Enum.map(devices, &%{canonical_device_uid: &1}))
  end

  defp claim_schedule(playbook) do
    %{rows: [[id, owner]]} =
      Repo.query!(
        """
        INSERT INTO platform.ansible_weekly_delegations
          (id, owner_id, group_id, playbook_id, weekly, confirmation, state, next_at, expires_at, inserted_at)
        VALUES (gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), $1, 'Mon@03:00',
                'reviewed', 'claimed', now() AT TIME ZONE 'utc',
                (now() AT TIME ZONE 'utc')+interval '7 days', now() AT TIME ZONE 'utc')
        RETURNING id::text, owner_id::text
        """,
        [playbook]
      )

    {id, owner}
  end

  test "weekly recovery pauses a launch missing its attestation" do
    assert_paused_on_recovery(0)
  end

  test "weekly recovery pauses an expired planned launch without a command" do
    assert_paused_on_recovery(61)
  end

  test "weekly command handoff bounds TTL and rechecks the armed operation before sending" do
    for change <- [
          "state='revoked'",
          "owner_id=gen_random_uuid()",
          "operation_id=gen_random_uuid()",
          "next_at=next_at-interval '16 minutes'",
          "expires_at=(clock_timestamp() AT TIME ZONE 'utc')"
        ] do
      {uuid, fixture, attempt, now} = weekly_launch()
      leased = claim_launch(attempt, now)

      Repo.query!(
        """
        UPDATE platform.ansible_weekly_delegations
        SET next_at=(clock_timestamp() AT TIME ZONE 'utc')+interval '168 hours'-interval '15 minutes'+interval '8 seconds'
        WHERE id=$1
        """,
        [uuid]
      )

      assert {:ok, cutoff} =
               WeeklyDelegation.dispatch_deadline(fixture.operation, leased.lease_expires_at)

      assert DateTime.diff(cutoff, DateTime.utc_now()) in 1..8
      queue_command(leased)

      Repo.query!("UPDATE platform.ansible_weekly_delegations SET #{change} WHERE id=$1", [uuid])

      assert {:error, {:launch_not_sent, :delegation_changed}} =
               Dispatcher.with_launch_lease(
                 :send,
                 leased.command_id,
                 leased.lease_token,
                 60,
                 fn _, _ ->
                   flunk("changed delegation reached the session")
                 end
               )

      assert {:ok, command} = AgentCommand.get_by_id(leased.command_id, actor: @actor)
      assert command.status == :failed
      assert command.failure_reason == "launch_not_sent"
      assert {:ok, stored} = Attempt.get_by_command_id(leased.command_id, actor: @actor)
      assert stored.state == :failed

      assert {:ok, recoverable} =
               Attempt.list_recoverable(DateTime.shift(now, minute: 2), actor: @actor)

      refute Enum.any?(recoverable, &(&1.id == leased.id))

      assert {:ok, nil} =
               AutomationTargetHold.get_active_for_device(fixture.device_uid, actor: @actor)

      if String.starts_with?(change, "next_at") or String.starts_with?(change, "expires_at") do
        assert weekly_state(uuid) == [["paused", "failed"]]
      end
    end
  end

  test "an expired lease blocks handoff even with a valid weekly slot" do
    {uuid, _fixture, attempt, now} = weekly_launch()
    leased = claim_launch(attempt, DateTime.shift(now, second: -20))

    assert {:error, {:launch_not_sent, :launch_lease_unavailable}} =
             Dispatcher.with_launch_lease(
               :create,
               leased.command_id,
               leased.lease_token,
               60,
               fn _, _ ->
                 flunk("expired command reached the session")
               end
             )

    assert weekly_state(uuid) == [["paused", "failed"]]
  end

  test "an armed weekly slot cannot authorize a missing owner at creation or send" do
    for phase <- [:create, :send] do
      {uuid, _fixture, attempt, now} = weekly_launch()
      leased = claim_launch(attempt, now)
      if phase == :send, do: queue_command(leased)

      assert {:error,
              {:launch_not_sent,
               %Invalid{
                 errors: [%NotFound{resource: User}]
               }}} =
               Dispatcher.with_launch_lease(
                 phase,
                 leased.command_id,
                 leased.lease_token,
                 60,
                 fn _, _ ->
                   flunk("missing owner retained launch authority")
                 end
               )

      assert weekly_state(uuid) == [["paused", "failed"]]

      if phase == :send do
        assert {:ok, %{status: :failed, failure_reason: "launch_not_sent"}} =
                 AgentCommand.get_by_id(leased.command_id, actor: @actor)
      end
    end
  end

  test "ordinary launches recheck owner authority at creation and send" do
    for phase <- [:create, :send] do
      fixture = fixture(:dispatching, "serviceradar_api")
      now = DateTime.utc_now()
      {:ok, attempt} = Attempt.create_planned(launch_attrs(fixture, now), actor: @actor)
      leased = claim_launch(attempt, now)
      if phase == :send, do: queue_command(leased)

      assert {:error,
              {:launch_not_sent,
               %Invalid{
                 errors: [%NotFound{resource: User}]
               }}} =
               Dispatcher.with_launch_lease(
                 phase,
                 leased.command_id,
                 leased.lease_token,
                 60,
                 fn _, _ ->
                   flunk("ordinary launch retained missing owner authority")
                 end
               )

      assert {:ok, %{state: :failed}} =
               AutomationOperation.get_by_id(fixture.operation.id, actor: @actor)

      if phase == :send do
        assert {:ok, %{status: :failed, failure_reason: "launch_not_sent"}} =
                 AgentCommand.get_by_id(leased.command_id, actor: @actor)
      end
    end
  end

  test "a crashed launch with an expired lease pauses on drift or deadline expiry" do
    for elapsed <- [16, 61] do
      {uuid, _fixture, attempt, now} = weekly_launch()
      leased = claim_launch(attempt, now)
      assert_paused_on_recovery(uuid, leased, DateTime.shift(now, second: elapsed))
    end
  end

  test "a stale lease or queued snapshot cannot deny an accepted launch" do
    {uuid, _fixture, attempt, now} = weekly_launch()
    leased = claim_launch(attempt, now)
    id = leased.command_id
    token = leased.lease_token
    {:ok, queued} = queue_command(leased)

    assert {:error, :launch_lease_unavailable} =
             Dispatcher.reject_before_send(id, Ash.UUID.generate(), :control_session_unavailable)

    assert {:error, :launch_lease_unavailable} =
             Dispatcher.with_launch_lease(:create, id, token, 60, fn _, _ ->
               flunk("existing command was recreated")
             end)

    assert {:ok, sent} = AgentCommand.mark_sent(queued, %{}, actor: @actor)
    assert {:error, _} = AgentCommand.fail_unsent_launch(queued, %{}, actor: @actor)

    assert {:error, :launch_lease_unavailable} =
             Dispatcher.reject_before_send(id, token, :control_session_unavailable)

    assert {:ok, %{status: :sent, sent_at: sent_at}} = AgentCommand.get_by_id(id, actor: @actor)
    assert sent_at == sent.sent_at

    assert {:ok, %{state: :dispatching, lease_token: ^token}} =
             Attempt.get_by_command_id(id, actor: @actor)

    assert weekly_state(uuid) == [["armed", "dispatching"]]
  end

  test "a command accepted after the recovery scan prevents expired lease reuse" do
    {uuid, _fixture, attempt, now} = weekly_launch()
    leased = claim_launch(attempt, now)

    queue_command(leased)

    assert %{attempts: 1} =
             Recovery.recover_once(
               now: DateTime.shift(now, second: 16),
               attempt_lister: fn _ -> {:ok, [leased]} end,
               command_fetcher: fn _ -> {:ok, nil} end,
               dispatcher: fn _ -> send(self(), :relaunched) end
             )

    refute_received :relaunched
    assert {:ok, stored} = Attempt.get_by_command_id(leased.command_id, actor: @actor)
    assert stored.state == :dispatching
    assert stored.lease_token == leased.lease_token
    assert weekly_state(uuid) == [["armed", "dispatching"]]
  end

  test "stale recovery cannot fail a claimed or accepted weekly launch" do
    {uuid, fixture, attempt, now} = weekly_launch()
    resources = Map.put(fixture, :targets, [fixture.target])
    leased = claim_launch(attempt, now)

    for snapshot <- [attempt, leased] do
      assert {:error, _} = Contraction.deny(snapshot, resources, :controller_disabled, now)
    end

    assert {:ok, accepted} =
             Attempt.mark_dispatched(
               leased,
               %{
                 lease_token: leased.lease_token,
                 dispatched_at: now,
                 next_attempt_at: DateTime.shift(now, second: 1)
               },
               actor: @actor
             )

    for snapshot <- [attempt, accepted] do
      assert {:error, _} = Contraction.deny(snapshot, resources, :controller_disabled, now)
    end

    assert %{attempts: 1} =
             Recovery.recover_once(
               now: DateTime.shift(now, second: 61),
               attempt_lister: fn _ -> {:ok, [attempt]} end
             )

    assert {:ok, stored} = Attempt.get_by_command_id(attempt.command_id, actor: @actor)
    assert stored.state == :dispatched
    assert weekly_state(uuid) == [["armed", "dispatching"]]
  end

  defp queue_command(leased) do
    assert {:ok, _} =
             AgentCommand.create_command_with_id(
               %{
                 command_id: leased.command_id,
                 command_type: leased.command_type,
                 agent_id: leased.dispatch_agent_id,
                 partition_id: leased.dispatch_partition_id,
                 payload: %{},
                 context: %{},
                 ttl_seconds: 60
               },
               actor: @actor
             )
  end

  defp claim_launch(attempt, now) do
    assert {:ok, leased} =
             Attempt.claim_dispatch(
               attempt,
               %{
                 lease_token: Ash.UUID.generate(),
                 lease_expires_at: DateTime.shift(now, second: 15),
                 now: now
               },
               actor: @actor
             )

    leased
  end

  defp weekly_launch(uid \\ nil) do
    id = Ecto.UUID.generate()
    fixture = fixture(:dispatching, "weekly:" <> id, uid)
    now = DateTime.utc_now()
    {:ok, attempt} = Attempt.create_planned(launch_attrs(fixture, now), actor: @actor)

    sql = """
    INSERT INTO platform.ansible_weekly_delegations
      (id, owner_id, group_id, playbook_id, weekly, confirmation, state, next_at,
       expires_at, inserted_at, operation_id)
    VALUES ($1, $3, gen_random_uuid(), gen_random_uuid(), 'Mon@03:00',
            'reviewed', 'armed', (now() AT TIME ZONE 'utc')+interval '7 days',
            (now() AT TIME ZONE 'utc')+interval '14 days', now() AT TIME ZONE 'utc', $2)
    """

    uuid = Ecto.UUID.dump!(id)

    Repo.query!(sql, [
      uuid,
      Ecto.UUID.dump!(fixture.operation.id),
      Ecto.UUID.dump!(fixture.operation.initiator_principal_id)
    ])

    {uuid, fixture, attempt, now}
  end

  defp assert_paused_on_recovery(elapsed) do
    {uuid, _fixture, attempt, now} = weekly_launch()
    assert_paused_on_recovery(uuid, attempt, DateTime.shift(now, second: elapsed))
  end

  defp assert_paused_on_recovery(uuid, attempt, now) do
    assert %{attempts: 1} =
             Recovery.recover_once(
               now: now,
               attempt_lister: fn _ -> {:ok, [attempt]} end
             )

    assert {:ok, stored} = Attempt.get_by_command_id(attempt.command_id, actor: @actor)
    assert stored.state == :failed
    assert stored.outcome_code == "current_authority_denied"

    assert weekly_state(uuid) == [["paused", "failed"]]
  end

  defp weekly_state(uuid) do
    Repo.query!(
      """
      SELECT d.state, o.state FROM platform.ansible_weekly_delegations d
      JOIN platform.ansible_automation_operations o ON o.id=d.operation_id WHERE d.id=$1
      """,
      [uuid]
    ).rows
  end

  defp launch_attrs(fixture, now) do
    {:ok, request} = Contract.launch_request(fixture.operation, fixture.execution)

    {:ok, attrs} =
      Contract.build_attempt(
        %{
          operation_id: fixture.operation.id,
          execution_id: fixture.execution.id,
          controller_id: fixture.controller_id,
          dispatch_agent_id: "edge-secure-db",
          dispatch_partition_id: "example-partition"
        },
        fixture.execution,
        request,
        stage: :launch_job,
        purpose: :accepted_job_proof,
        command_type: "awx.launch_job",
        deadline_at: DateTime.shift(now, minute: 1)
      )

    attrs
  end

  defp fixture(state, source \\ "db_test", uid \\ nil) do
    suffix = System.unique_integer([:positive])
    controller_id = Ash.UUID.generate()
    membership_id = Ash.UUID.generate()
    device_uid = uid || "sr:secure-execution-db-#{suffix}"
    source_fingerprint = "sha256:" <> String.duplicate("d", 64)

    if is_nil(uid) do
      SQL.query!(Repo, "INSERT INTO platform.ocsf_devices (uid) VALUES ($1)", [device_uid])
    end

    SQL.query!(
      Repo,
      """
      INSERT INTO platform.ansible_controllers
        (id, name, base_url, agent_id, credential_secret_id,
         sync_credential_secret_id, execution_credential_secret_id)
      VALUES (($1::text)::uuid, $2, 'https://awx.example.test', 'edge-secure-db',
              ($3::text)::uuid, ($3::text)::uuid, ($4::text)::uuid)
      """,
      [
        controller_id,
        "secure-execution-db-#{suffix}",
        # ansible_controllers.*credential_secret_id are foreign keys onto
        # network_credential_secrets; a generated UUID references nothing.
        CredentialIntegrationFixtures.secret_id!(),
        CredentialIntegrationFixtures.secret_id!()
      ]
    )

    SQL.query!(
      Repo,
      """
      INSERT INTO platform.ansible_awx_host_memberships
        (id, controller_id, inventory_id, awx_host_id, canonical_device_uid,
         source_generation, host_name, ansible_host, enabled, current,
         last_seen_at, link_disposition, source_fingerprint)
      VALUES (($1::text)::uuid, ($2::text)::uuid, 34, 7, $3, 3,
              'farm01-pve01', '192.168.2.22', true, true,
              (now() AT TIME ZONE 'utc'), 'approved', $4)
      """,
      [membership_id, controller_id, device_uid, source_fingerprint]
    )

    attrs = operation_attrs(membership_id, source, Ecto.UUID.generate())
    {:ok, operation} = AutomationOperation.create_operation(attrs, actor: @actor)

    {:ok, operation} =
      AutomationOperation.record_state(operation, %{state: state}, actor: @actor)

    {:ok, execution} =
      AutomationExecution.create_execution(
        %{
          operation_id: operation.id,
          controller_id: controller_id,
          inventory_id: 34,
          job_template_id: 42,
          project_id: 3,
          scm_revision: String.duplicate("a", 40),
          content_sha256: String.duplicate("b", 64),
          execution_environment_id: 4,
          machine_credential_id: 5,
          credential_snapshot: %{"credential_ids" => [5]},
          check_mode: false,
          host_limit: "farm01-pve01",
          dispatch_id: Ash.UUID.generate(),
          snapshot_digest: String.duplicate("c", 64),
          metadata: %{"awx_created_by_id" => 11}
        },
        actor: @actor
      )

    {:ok, execution} =
      AutomationExecution.record_state(execution, %{state: state}, actor: @actor)

    {:ok, target} =
      AutomationExecutionTarget.create_target(
        %{
          execution_id: execution.id,
          membership_id: membership_id,
          canonical_device_uid: device_uid,
          controller_id: controller_id,
          inventory_id: 34,
          awx_host_id: 7,
          membership_generation: 3,
          source_fingerprint: source_fingerprint,
          host_name: "farm01-pve01",
          ansible_host: "192.168.2.22",
          snapshot_digest: String.duplicate("d", 64)
        },
        actor: @actor
      )

    %{
      operation: operation,
      execution: execution,
      target: target,
      controller_id: controller_id,
      device_uid: device_uid
    }
  end

  defp operation_attrs(membership_id, source, owner) do
    %{
      tenant_id: "platform",
      action: "ansible.playbook.run",
      mutating: true,
      check_mode: false,
      initiator_principal_type: :human,
      initiator_principal_id: owner,
      authorization_version: String.duplicate("1", 64),
      authority_ceiling: %{"target_membership_ids" => [membership_id]},
      approval_snapshot: %{},
      request_source: source,
      declared_inputs: %{},
      input_classifications: %{},
      input_digest: String.duplicate("2", 64),
      target_digest: String.duplicate("3", 64),
      callback_actions: [],
      run_budget: %{},
      metadata: %{}
    }
  end
end
