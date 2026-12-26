defmodule ServiceRadar.Automation.Ansible.AutomationSecureExecutionCommandAttempt do
  @moduledoc """
  Durable outbox and replay ledger for one hardened non-callback AWX command.

  Callback-enabled executions have a distinct attempt resource and schema.
  This row is valid only for an execution whose operation has no callback
  actions.
  """

  use Ash.Resource,
    domain: ServiceRadar.Automation.Ansible,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Automation.Ansible.WeeklyDelegation
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ansible.runs.view"}

  postgres do
    table "automation_secure_execution_command_attempts"
    repo ServiceRadar.Repo
    schema "platform"

    identity_index_names unique_command: "automation_secure_execution_attempts_command_uidx",
                         unique_stage_attempt:
                           "automation_secure_execution_attempts_stage_attempt_uidx",
                         one_active_stage:
                           "automation_secure_execution_attempts_active_stage_uidx"

    identity_wheres_to_sql one_active_stage:
                             "state IN ('planned', 'dispatching', 'dispatched', 'processing', 'waiting')"

    references do
      reference :operation, on_delete: :restrict
      reference :execution, on_delete: :restrict
      reference :controller, on_delete: :restrict
    end

    check_constraints do
      check_constraint :request_digest, "automation_secure_execution_attempts_digest_check",
        check:
          "request_digest ~ '^[0-9a-f]{64}$' AND context_digest ~ '^[0-9a-f]{64}$' AND (result_digest IS NULL OR result_digest ~ '^[0-9a-f]{64}$')",
        message: "must be a lowercase SHA-256 digest"

      check_constraint :request_schema_version,
                       "automation_secure_execution_attempts_schema_check",
                       check:
                         "request_schema_version = 'serviceradar.automation_execution_command/v1'",
                       message: "must use the supported secure execution command schema"

      check_constraint :command_type, "automation_secure_execution_attempts_stage_command_check",
        check: """
        (stage = 'launch_job' AND command_type = 'awx.launch_job' AND purpose = 'accepted_job_proof' AND expected_job_id IS NULL)
        OR (stage = 'fetch_job' AND command_type = 'awx.fetch_job' AND purpose IN ('accepted_job_proof', 'scope_poll', 'terminal_poll') AND expected_job_id IS NOT NULL)
        OR (stage = 'list_recent_jobs' AND command_type = 'awx.list_recent_jobs' AND purpose = 'launch_reconciliation' AND expected_job_id IS NULL)
        OR (stage = 'fetch_host_summaries' AND command_type = 'awx.fetch_job_host_summaries' AND purpose IN ('host_scope_proof', 'terminal_confirmation') AND expected_job_id IS NOT NULL)
        OR (stage = 'cancel_job' AND command_type = 'awx.cancel_job' AND purpose = 'terminal_cleanup' AND expected_job_id IS NOT NULL)
        """,
        message: "must match its bounded secure execution stage contract"

      check_constraint :attempt, "automation_secure_execution_attempts_bounds_check",
        check: """
        attempt BETWEEN 1 AND 1000
        AND dispatch_agent_id <> ''
        AND (expected_job_id IS NULL OR expected_job_id > 0)
        AND cardinality(candidate_job_ids) <= 5000
        AND 0 < ALL(candidate_job_ids)
        AND array_position(candidate_job_ids, NULL) IS NULL
        AND state IN ('planned', 'dispatching', 'dispatched', 'processing', 'waiting', 'succeeded', 'failed', 'ambiguous')
        """,
        message: "must stay within the bounded secure execution domain"

      check_constraint :next_attempt_at, "automation_secure_execution_attempts_deadline_check",
        check: "next_attempt_at IS NULL OR next_attempt_at <= deadline_at",
        message: "must not exceed the command deadline"

      check_constraint :reconcile_after, "automation_secure_execution_attempts_reconcile_check",
        check:
          "(stage = 'list_recent_jobs' AND reconcile_after IS NOT NULL) OR (stage <> 'list_recent_jobs' AND reconcile_after IS NULL)",
        message: "must be present only for launch reconciliation"

      check_constraint :terminal_job_snapshot,
                       "automation_secure_execution_attempts_terminal_evidence_check",
                       check:
                         "(purpose = 'terminal_confirmation' AND terminal_job_snapshot IS NOT NULL) OR (purpose <> 'terminal_confirmation' AND terminal_job_snapshot IS NULL)",
                       message: "must be present only for terminal confirmation"

      check_constraint :lease_token, "automation_secure_execution_attempts_lease_check",
        check: """
        (state IN ('dispatching', 'processing') AND lease_token IS NOT NULL AND lease_expires_at IS NOT NULL)
        OR (state NOT IN ('dispatching', 'processing') AND lease_token IS NULL AND lease_expires_at IS NULL)
        """,
        message: "must exactly match a leased state"

      check_constraint :processed_at, "automation_secure_execution_attempts_terminal_check",
        check: """
        (state IN ('succeeded', 'failed', 'ambiguous') AND processed_at IS NOT NULL AND outcome_code IS NOT NULL AND next_attempt_at IS NULL)
        OR (state NOT IN ('succeeded', 'failed', 'ambiguous') AND processed_at IS NULL)
        """,
        message: "must exactly match a terminal state"
    end
  end

  code_interface do
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_command_id, action: :by_command_id, args: [:command_id]
    define :list_for_execution, action: :for_execution, args: [:execution_id]
    define :list_recoverable, action: :recoverable, args: [:now]
    define :create_planned, action: :create_planned
    define :claim_dispatch, action: :claim_dispatch
    define :mark_dispatched, action: :mark_dispatched
    define :release_dispatch, action: :release_dispatch
    define :mark_processing, action: :mark_processing
    define :mark_succeeded, action: :mark_succeeded
    define :mark_failed, action: :mark_failed
    define :mark_ambiguous, action: :mark_ambiguous
    define :deny_before_dispatch, action: :deny_before_dispatch
    define :deny_incomplete, action: :deny_incomplete
    define :mark_deadline_elapsed, action: :mark_deadline_elapsed
  end

  actions do
    read :read do
      primary? true
    end

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_command_id do
      argument :command_id, :uuid, allow_nil?: false
      get? true
      filter expr(command_id == ^arg(:command_id))
    end

    read :for_execution do
      argument :execution_id, :uuid, allow_nil?: false
      filter expr(execution_id == ^arg(:execution_id))
      prepare build(sort: [inserted_at: :asc, stage: :asc, attempt: :asc])
    end

    read :recoverable do
      argument :now, :utc_datetime_usec, allow_nil?: false

      filter expr(
               (state == :planned and
                  (is_nil(next_attempt_at) or next_attempt_at <= ^arg(:now))) or
                 (state == :waiting and next_attempt_at <= ^arg(:now)) or
                 (state == :dispatched and next_attempt_at <= ^arg(:now)) or
                 (state in [:dispatching, :processing] and lease_expires_at <= ^arg(:now))
             )

      prepare build(sort: [next_attempt_at: :asc_nils_first, inserted_at: :asc], limit: 100)
    end

    create :create_planned do
      primary? true

      accept [
        :operation_id,
        :execution_id,
        :controller_id,
        :dispatch_agent_id,
        :dispatch_partition_id,
        :stage,
        :purpose,
        :attempt,
        :command_id,
        :command_type,
        :request_schema_version,
        :request_digest,
        :context_digest,
        :expected_job_id,
        :reconcile_after,
        :terminal_job_snapshot,
        :candidate_job_ids,
        :deadline_at,
        :next_attempt_at
      ]
    end

    update :claim_dispatch do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      argument :lease_expires_at, :utc_datetime_usec, allow_nil?: false
      argument :now, :utc_datetime_usec, allow_nil?: false

      filter expr(
               (state == :planned and
                  (is_nil(next_attempt_at) or next_attempt_at <= ^arg(:now))) or
                 (state == :waiting and next_attempt_at <= ^arg(:now)) or
                 (stage != :launch_job and state == :dispatching and lease_expires_at <= ^arg(:now))
             )

      change set_attribute(:state, :dispatching)
      change set_attribute(:lease_token, arg(:lease_token))
      change set_attribute(:lease_expires_at, arg(:lease_expires_at))
    end

    update :mark_dispatched do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      accept [:dispatched_at, :next_attempt_at]
      filter expr(state == :dispatching and lease_token == ^arg(:lease_token))
      change set_attribute(:state, :dispatched)
      change set_attribute(:last_error_code, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :release_dispatch do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      accept [:next_attempt_at, :last_error_code]
      filter expr(state == :dispatching and lease_token == ^arg(:lease_token))
      change set_attribute(:state, :waiting)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :mark_processing do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      argument :lease_expires_at, :utc_datetime_usec, allow_nil?: false
      argument :now, :utc_datetime_usec, allow_nil?: false
      accept [:processing_started_at]

      filter expr(
               state in [:dispatching, :dispatched, :waiting] or
                 (state == :processing and lease_expires_at <= ^arg(:now))
             )

      change set_attribute(:state, :processing)
      change set_attribute(:lease_token, arg(:lease_token))
      change set_attribute(:lease_expires_at, arg(:lease_expires_at))
    end

    update :mark_succeeded do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      accept [:processed_at, :outcome_code, :result_digest]
      filter expr(state == :processing and lease_token == ^arg(:lease_token))
      change set_attribute(:state, :succeeded)
      change set_attribute(:last_error_code, nil)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :mark_failed do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      accept [:processed_at, :outcome_code, :last_error_code, :result_digest]
      filter expr(state == :processing and lease_token == ^arg(:lease_token))
      change set_attribute(:state, :failed)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :mark_ambiguous do
      require_atomic? true
      argument :lease_token, :uuid, allow_nil?: false
      accept [:processed_at, :outcome_code, :last_error_code, :result_digest]
      filter expr(state == :processing and lease_token == ^arg(:lease_token))
      change set_attribute(:state, :ambiguous)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :deny_before_dispatch do
      require_atomic? true
      accept [:processed_at, :outcome_code, :last_error_code]
      filter expr(
               stage == :launch_job and state in [:planned, :waiting] and
                 is_nil(lease_token) and is_nil(dispatched_at)
             )

      change set_attribute(:state, :failed)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :deny_incomplete do
      require_atomic? true
      accept [:processed_at, :outcome_code, :last_error_code]
      filter expr(stage != :launch_job and state in [:planned, :waiting, :dispatching, :dispatched])
      change set_attribute(:state, :failed)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end

    update :mark_deadline_elapsed do
      require_atomic? true
      argument :now, :utc_datetime_usec, allow_nil?: false
      accept [:processed_at, :outcome_code, :last_error_code]

      filter expr(
               state in [:planned, :dispatching, :dispatched, :processing, :waiting] and
                 deadline_at <= ^arg(:now)
             )

      change set_attribute(:state, :ambiguous)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:lease_token, nil)
      change set_attribute(:lease_expires_at, nil)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    action_with_permission(
      [:read, :by_id, :by_command_id, :for_execution],
      @view_check
    )
  end

  changes do
    # Action filters describe which lifecycle transition is valid, while the
    # version guard makes ownership of that transition exclusive when multiple
    # recovery workers loaded the same row. Without this guard two callers can
    # both receive an apparently successful lease from the same stale struct.
    change optimistic_lock(:lock_version), on: [:update]
  end

  attributes do
    uuid_v7_primary_key :id
    attribute :operation_id, :uuid, allow_nil?: false, public?: true
    attribute :execution_id, :uuid, allow_nil?: false, public?: true
    attribute :controller_id, :uuid, allow_nil?: false, public?: true
    attribute :dispatch_agent_id, :string, allow_nil?: false, public?: true
    attribute :dispatch_partition_id, :string, allow_nil?: true, public?: true

    attribute :stage, :atom do
      allow_nil? false
      public? true

      constraints one_of: [
                    :launch_job,
                    :fetch_job,
                    :list_recent_jobs,
                    :fetch_host_summaries,
                    :cancel_job
                  ]
    end

    attribute :purpose, :atom do
      allow_nil? false
      public? true

      constraints one_of: [
                    :accepted_job_proof,
                    :launch_reconciliation,
                    :scope_poll,
                    :host_scope_proof,
                    :terminal_poll,
                    :terminal_confirmation,
                    :terminal_cleanup
                  ]
    end

    attribute :attempt, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1, max: 1_000
    end

    attribute :command_id, :uuid, allow_nil?: false, public?: true
    attribute :command_type, :string, allow_nil?: false, public?: true

    attribute :request_schema_version, :string do
      allow_nil? false
      default "serviceradar.automation_execution_command/v1"
      public? true
    end

    attribute :request_digest, :string, allow_nil?: false, public?: true
    attribute :context_digest, :string, allow_nil?: false, public?: true
    attribute :result_digest, :string, allow_nil?: true, public?: true

    attribute :expected_job_id, :integer do
      allow_nil? true
      public? true
      constraints min: 1
    end

    attribute :reconcile_after, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :terminal_job_snapshot, :map, allow_nil?: true, public?: true

    attribute :candidate_job_ids, {:array, :integer},
      allow_nil?: false,
      default: [],
      public?: true,
      constraints: [items: [min: 1], max_length: 50]

    attribute :state, :atom do
      allow_nil? false
      default :planned
      public? true

      constraints one_of: [
                    :planned,
                    :dispatching,
                    :dispatched,
                    :processing,
                    :waiting,
                    :succeeded,
                    :failed,
                    :ambiguous
                  ]
    end

    attribute :lock_version, :integer, allow_nil?: false, default: 1, public?: false

    attribute :deadline_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :next_attempt_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :lease_token, :uuid, allow_nil?: true, public?: false, sensitive?: true
    attribute :lease_expires_at, :utc_datetime_usec, allow_nil?: true, public?: false
    attribute :dispatched_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :processing_started_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :processed_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :outcome_code, :string, allow_nil?: true, public?: true
    attribute :last_error_code, :string, allow_nil?: true, public?: true
    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :operation, ServiceRadar.Automation.Ansible.AutomationOperation do
      define_attribute? false
      source_attribute :operation_id
    end

    belongs_to :execution, ServiceRadar.Automation.Ansible.AutomationExecution do
      define_attribute? false
      source_attribute :execution_id
    end

    belongs_to :controller, ServiceRadar.Automation.Ansible.Controller do
      define_attribute? false
      source_attribute :controller_id
    end
  end

  identities do
    identity :unique_command, [:command_id]
    identity :unique_stage_attempt, [:execution_id, :stage, :purpose, :attempt]

    identity :one_active_stage, [:execution_id, :stage, :purpose],
      where: expr(state in [:planned, :dispatching, :dispatched, :processing, :waiting])
  end

  def with_launch_lease(repo, command_id, token, ttl, handoff) do
    sql = """
    SELECT LEAST(a.lease_expires_at, a.deadline_at, c.expires_at), o.id::text, o.request_source,
           o.initiator_principal_id
    FROM platform.automation_secure_execution_command_attempts a
    JOIN platform.ansible_automation_operations o ON o.id=a.operation_id
    LEFT JOIN platform.agent_commands c ON c.command_id=a.command_id
    WHERE (c.command_id IS NULL OR c.status='queued')
      AND a.command_id=$1::text::uuid AND a.lease_token=$2::text::uuid
      AND a.stage='launch_job' AND a.state='dispatching' AND o.state='dispatching'
      AND a.lease_expires_at > (clock_timestamp() AT TIME ZONE 'utc')
    FOR UPDATE OF a, o
    """

    repo.transact(fn ->
      with {:ok, %{rows: [[expiry, id, source, owner]]}} <- repo.query(sql, [command_id, token]),
           operation = %{id: id, request_source: source, initiator_principal_id: owner},
           deadline = DateTime.from_naive!(expiry, "Etc/UTC"),
           {:ok, limit} <- WeeklyDelegation.dispatch_deadline(repo, operation, deadline),
           now = DateTime.utc_now(),
           seconds when seconds > 0 <- min(ttl, DateTime.diff(limit, now, :second)) do
        handoff.(DateTime.truncate(now, :second), seconds)
      else
        {:error, _} = error -> error
        _ -> {:error, :launch_lease_unavailable}
      end
    end)
  end
end
