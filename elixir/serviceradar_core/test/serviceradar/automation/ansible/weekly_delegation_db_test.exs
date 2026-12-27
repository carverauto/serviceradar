defmodule ServiceRadar.Automation.Ansible.WeeklyDelegationDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Automation.Ansible.AutomationOperation
  alias ServiceRadar.Automation.Ansible.SecureLaunchResolver
  alias ServiceRadar.Automation.Ansible.WeeklyDelegation
  alias ServiceRadar.Automation.Ansible.WeeklySchedule
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @table "platform.ansible_weekly_delegations"

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    binding = %{id: Ecto.UUID.generate(), binding_version: 1}
    member = %{id: Ecto.UUID.generate(), host_name: "example", ansible_host: "192.0.2.8"}
    state = %{binding: binding, memberships: [member]}

    resolve = fn actor, params ->
      {:ok, actor,
       %{
         confirmation: "reviewed",
         target_review: SecureLaunchResolver.target_review(binding, [member]),
         membership_ids: [member.id],
         playbook_id: params["playbook_id"],
         job_template_id: 17
       }}
    end

    launch = fn request, opts ->
      :ok = opts[:delegation_guard].(state)

      operation = %{
        id: Ecto.UUID.generate(),
        request_source: request.request_source,
        initiator_principal_id: request.actor.id
      }

      :ok =
        WeeklyDelegation.record_operation(operation, [
          %{canonical_device_uid: "sr:example-device"}
        ])

      send(self(), {:persisted, operation})
      {:ok, %{operation: operation}}
    end

    %{state: state, opts: [resolve: resolve, launch: launch]}
  end

  test "one tick records sixteen distinct due operations and advances each slot once", c do
    ids = for _ <- 1..16, do: insert_due()
    assert :ok = WeeklyDelegation.tick(c.opts)

    operations =
      for id <- ids do
        source = "weekly:" <> id
        assert_received {:persisted, %{request_source: ^source, id: operation}}
        assert [["armed", ^operation, true]] = status(id)
        operation
      end

    assert length(Enum.uniq(operations)) == 16
    refute_received {:persisted, _}

    assert :ok = WeeklyDelegation.tick(c.opts)
    refute_received {:persisted, _}

    for {id, operation} <- Enum.zip(ids, operations) do
      assert [["armed", ^operation, true]] = status(id)
    end
  end

  test "only the owner can read or revoke a reviewed schedule" do
    owner = %{id: Ecto.UUID.generate()}
    other = %{id: Ecto.UUID.generate()}
    now = DateTime.utc_now()

    attrs = %{
      owner_id: owner.id,
      group_id: Ecto.UUID.generate(),
      playbook_id: Ecto.UUID.generate(),
      weekly: "Sun@03:00",
      confirmation: "reviewed",
      next_at: DateTime.shift(now, day: 1),
      expires_at: DateTime.shift(now, day: 8)
    }

    assert {:ok, %{id: id}} =
             Ash.create(WeeklySchedule, attrs,
               action: :arm,
               actor: SystemActor.system(:weekly_delegation_test)
             )

    assert {:ok, %{schedules: [%{id: ^id, state: "armed"} = listed]}} =
             WeeklyDelegation.list(owner)

    refute Map.has_key?(listed, :confirmation)
    assert {:ok, []} = Ash.read(WeeklySchedule, actor: other)
    assert {:error, :not_found} = WeeklyDelegation.revoke(other, id)
    assert [["armed", nil, false]] = status(id)
    assert {:ok, %{state: "revoked"}} = WeeklyDelegation.revoke(owner, id)
    assert [["revoked", nil, false]] = status(id)
  end

  test "only the same owner's exact active schedule is a duplicate" do
    id = insert_due()

    copy = fn owner, weekly ->
      Repo.query!(
        """
        INSERT INTO #{@table}
          (id, owner_id, group_id, playbook_id, weekly, confirmation, state, next_at, expires_at, inserted_at)
        SELECT gen_random_uuid(), #{owner}, group_id, playbook_id, $2, confirmation, 'armed',
               next_at, expires_at, inserted_at FROM #{@table} WHERE id=$1
        ON CONFLICT DO NOTHING
        """,
        [Ecto.UUID.dump!(id), weekly]
      ).num_rows
    end

    assert copy.("owner_id", "Sun@03:00") == 0
    assert copy.("owner_id", "Fri@03:00") == 1
    assert copy.("gen_random_uuid()", "Sun@03:00") == 1
    update(id, "state='revoked'")
    assert copy.("owner_id", "Sun@03:00") == 1
  end

  test "revocation does not release a group while its operation is unresolved" do
    id = insert_due()
    update(id, "state='revoked', operation_id=gen_random_uuid()")

    %{rows: [[other, owner]]} =
      Repo.query!(
        """
        INSERT INTO #{@table}
          (id, owner_id, group_id, playbook_id, weekly, confirmation, state, next_at, expires_at, inserted_at)
        SELECT gen_random_uuid(), gen_random_uuid(), group_id, playbook_id, weekly, confirmation,
               'claimed', next_at, expires_at, inserted_at FROM #{@table} WHERE id=$1
        RETURNING id::text, owner_id::text
        """,
        [Ecto.UUID.dump!(id)]
      )

    operation = %{
      id: Ecto.UUID.generate(),
      request_source: "weekly:" <> other,
      initiator_principal_id: owner
    }

    assert {:error, :delegation_changed} =
             WeeklyDelegation.record_operation(operation, [
               %{canonical_device_uid: "sr:example-device"}
             ])

    assert [["claimed", nil, false]] = status(other)
  end

  test "only a successful prior operation permits another weekly run", c do
    actor = SystemActor.system(:weekly_delegation_test)

    for state <- [:running, :failed, :succeeded] do
      id = insert_due()

      {:ok, op} =
        AutomationOperation.create_operation(
          %{
            tenant_id: "platform",
            action: "ansible.playbook.run",
            mutating: true,
            check_mode: false,
            initiator_principal_type: :human,
            initiator_principal_id: Ecto.UUID.generate(),
            authorization_version: String.duplicate("1", 64),
            authority_ceiling: %{"target_membership_ids" => [Ecto.UUID.generate()]},
            approval_snapshot: %{},
            request_source: "weekly:" <> id,
            declared_inputs: %{},
            input_classifications: %{},
            input_digest: String.duplicate("2", 64),
            target_digest: String.duplicate("3", 64),
            callback_actions: [],
            run_budget: %{},
            metadata: %{}
          },
          actor: actor
        )

      {:ok, _} = AutomationOperation.record_state(op, %{state: state}, actor: actor)

      Repo.query!("UPDATE #{@table} SET operation_id=$1 WHERE id=$2", [
        Ecto.UUID.dump!(op.id),
        Ecto.UUID.dump!(id)
      ])

      WeeklyDelegation.tick(c.opts)

      if state == :succeeded do
        assert_received {:persisted, next}
        assert next.id != op.id
        assert [["armed", _, true]] = status(id)
      else
        refute_received {:persisted, _}
        assert [["paused", _, false]] = status(id)
      end
    end
  end

  test "denied claims pause before launch", c do
    for change <- [
          "confirmation='stale'",
          "expires_at=(now() AT TIME ZONE 'utc')-interval '1 minute'",
          "next_at=(now() AT TIME ZONE 'utc')-interval '16 minutes'",
          "operation_id=gen_random_uuid()"
        ] do
      id = insert_due()
      update(id, change)
      WeeklyDelegation.tick(c.opts)
      assert [["paused", _, _]] = status(id)
    end

    id = insert_due()
    WeeklyDelegation.tick(Keyword.put(c.opts, :resolve, &denied/2))
    assert [["paused", nil, false]] = status(id)
    refute_received {:persisted, _}
  end

  test "the UTC slot is independent of the database session time zone", c do
    for zone <- ["America/Chicago", "Asia/Tokyo"] do
      Repo.query!("SET LOCAL TIME ZONE '#{zone}'")
      due = insert_due()
      future = insert_due()
      update(future, "next_at=next_at+interval '1 hour'")

      assert :ok = WeeklyDelegation.tick(c.opts)
      assert_received {:persisted, operation}
      assert operation.request_source == "weekly:" <> due
      assert :ok = authorize(due, operation, c)
      assert [["armed", nil, false]] = status(future)
      refute_received {:persisted, _}
    end
  end

  test "recovery rechecks owner, operation, approval, slot, endpoint and revocation", c do
    for change <- [:owner, :operation, :authority, :endpoint, :review, :expired, :late, :revoked] do
      id = insert_due()
      WeeklyDelegation.tick(c.opts)
      assert_received {:persisted, op}
      assert :ok = authorize(id, op, c)

      denied_op = if change == :operation, do: %{op | id: Ecto.UUID.generate()}, else: op

      result =
        case change do
          :owner ->
            authorize(id, %{op | initiator_principal_id: Ecto.UUID.generate()}, c)

          :operation ->
            authorize(id, denied_op, c)

          :authority ->
            authorize(id, op, %{c | opts: [resolve: &denied/2]})

          :endpoint ->
            member = %{hd(c.state.memberships) | ansible_host: "192.0.2.9"}
            authorize(id, op, put_in(c, [:state, :memberships], [member]))

          :review ->
            update(id, "confirmation='changed'")
            authorize(id, op, c)

          :expired ->
            update(id, "expires_at=(now() AT TIME ZONE 'utc')")
            authorize(id, op, c)

          :late ->
            update(id, "next_at=next_at-interval '20 minutes'")
            authorize(id, op, c)

          :revoked ->
            {:ok, _} = WeeklyDelegation.revoke(%{id: op.initiator_principal_id}, id)
            authorize(id, op, c)
        end

      assert {:error, :delegation_changed} = result
      assert :ok = WeeklyDelegation.pause_denied(denied_op)
      expected = %{revoked: "revoked", operation: "armed"}[change] || "paused"
      assert [[^expected, _, _]] = status(id)
    end
  end

  defp denied(_, _), do: {:error, :current_authority_denied}

  defp authorize(id, op, c) do
    WeeklyDelegation.authorize_dispatch(
      id,
      op.id,
      op.initiator_principal_id,
      c.state.binding,
      c.state.memberships,
      c.opts
    )
  end

  defp insert_due do
    id = Ecto.UUID.generate()

    sql = """
    INSERT INTO #{@table}
      (id, owner_id, group_id, playbook_id, weekly, confirmation, state, next_at, expires_at, inserted_at)
    VALUES ($1, gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), 'Sun@03:00',
            'reviewed', 'armed', (now() AT TIME ZONE 'utc')-interval '1 minute', (now() AT TIME ZONE 'utc')+interval '20 days', (now() AT TIME ZONE 'utc'))
    """

    Repo.query!(sql, [Ecto.UUID.dump!(id)])
    id
  end

  defp update(id, change) do
    Repo.query!("UPDATE #{@table} SET #{change} WHERE id=$1", [Ecto.UUID.dump!(id)])
  end

  defp status(id) do
    sql = """
    SELECT state, operation_id::text, next_at=inserted_at+interval '168 hours'-interval '1 minute'
    FROM #{@table} WHERE id=$1
    """

    Repo.query!(sql, [Ecto.UUID.dump!(id)]).rows
  end
end
