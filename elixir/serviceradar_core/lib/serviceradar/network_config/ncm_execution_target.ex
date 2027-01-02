defmodule ServiceRadar.NetworkConfig.NcmExecutionTarget do
  @moduledoc """
  Per-device DBOS-style durable step checkpoint for an `NcmExecution`.

  State machine (`AshStateMachine` + `AshOban`):
  `:pending -> :pre_backup -> :executing -> :post_backup -> :verifying -> :completed`
  plus `:rolling_back -> :rolled_back | :rollback_failed` and `:failed`.

  Each phase uses a deterministic `return_id` derived from
  `(execution_id, target_id, phase, attempt)` so pod crashes and restarts resume
  safely without double-pushing config changes.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStateMachine, AshOban],
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @resume_actor SystemActor.system(:ncm_orchestrator)
  @view_check {ActorHasPermission, permission: "ncm.configs.view"}

  @summary_fields [
    :id,
    :execution_id,
    :device_uid,
    :host,
    :vendor_syntax,
    :transport_used,
    :config_format,
    :rollback_paths,
    :dispatched_return_id,
    :dispatched_phase,
    :dispatched_at,
    :reconciliation_snapshot_revision_id,
    :is_canary,
    :state,
    :return_id,
    :attempt_count,
    :pre_revision_id,
    :post_revision_id,
    :last_error,
    :next_run_at,
    :started_at,
    :completed_at,
    :metadata,
    :inserted_at,
    :updated_at
  ]

  postgres do
    table "ncm_execution_targets"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names execution_device: "ncm_execution_targets_exec_device_uidx",
                         unique_return_id: "ncm_execution_targets_return_id_uidx"
  end

  state_machine do
    initial_states [:pending]
    default_initial_state :pending
    state_attribute :state

    transitions do
      transition :begin_pre_backup, from: :pending, to: :pre_backup
      transition :begin_executing, from: [:pending, :pre_backup], to: :executing
      transition :begin_post_backup, from: :executing, to: :post_backup
      transition :begin_verifying, from: [:executing, :post_backup], to: :verifying
      transition :complete, from: [:executing, :post_backup, :verifying], to: :completed

      transition :begin_rollback,
        from: [:executing, :post_backup, :verifying],
        to: :rolling_back

      transition :mark_rolled_back, from: :rolling_back, to: :rolled_back
      transition :mark_rollback_failed, from: :rolling_back, to: :rollback_failed
      transition :mark_indeterminate, from: :executing, to: :indeterminate

      transition :fail,
        from: [:pending, :pre_backup, :executing, :post_backup, :verifying],
        to: :failed
    end
  end

  oban do
    triggers do
      trigger :advance_due_ncm_targets do
        queue :edge
        default_actor @resume_actor
        scheduler_priority 0
        worker_priority 0
        extra_args &ServiceRadar.Oban.AshObanQueueResolver.job_meta/1
        read_action :due_for_resume
        scheduler_cron "* * * * *"
        action :resume_checkpoint
        scheduler_module_name ServiceRadar.NetworkConfig.NcmExecutionTarget.ResumeScheduler
        worker_module_name ServiceRadar.NetworkConfig.NcmExecutionTarget.ResumeWorker
      end
    end
  end

  code_interface do
    define :create, action: :create
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_return_id, action: :by_return_id, args: [:return_id]
    define :list_for_execution, action: :for_execution, args: [:execution_id]
    define :list_summary_for_execution, action: :for_execution_summary, args: [:execution_id]
    define :record_dispatch, action: :record_dispatch
    define :begin_rollback_verify, action: :begin_rollback_verify
    define :begin_pre_backup, action: :begin_pre_backup
    define :begin_executing, action: :begin_executing
    define :begin_post_backup, action: :begin_post_backup
    define :begin_verifying, action: :begin_verifying
    define :complete, action: :complete
    define :begin_rollback, action: :begin_rollback
    define :mark_rolled_back, action: :mark_rolled_back
    define :mark_rollback_failed, action: :mark_rollback_failed
    define :mark_indeterminate, action: :mark_indeterminate
    define :fail, action: :fail
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_return_id do
      argument :return_id, :string, allow_nil?: false
      get? true
      filter expr(return_id == ^arg(:return_id))
    end

    read :for_execution do
      argument :execution_id, :uuid, allow_nil?: false
      filter expr(execution_id == ^arg(:execution_id))
      prepare build(sort: [is_canary: :desc, inserted_at: :asc])
    end

    read :for_execution_summary do
      argument :execution_id, :uuid, allow_nil?: false
      filter expr(execution_id == ^arg(:execution_id))
      prepare build(sort: [is_canary: :desc, inserted_at: :asc], select: @summary_fields)
    end

    read :due_for_resume do
      filter expr(
               state in [
                 :pending,
                 :pre_backup,
                 :executing,
                 :post_backup,
                 :verifying,
                 :rolling_back
               ] and
                 not is_nil(next_run_at) and next_run_at <= now()
             )

      pagination keyset?: true, default_limit: 50
    end

    create :create do
      accept [
        :execution_id,
        :device_uid,
        :host,
        :vendor_syntax,
        :transport_used,
        :config_format,
        :rollback_paths,
        :is_canary,
        :return_id,
        :next_run_at,
        :metadata
      ]
    end

    update :resume_checkpoint do
      require_atomic? false
      accept [:next_run_at]

      change fn changeset, _ctx ->
        ServiceRadar.NetworkConfig.Orchestrator.resume_target_changeset(changeset)
      end
    end

    update :record_dispatch do
      accept [
        :return_id,
        :attempt_count,
        :dispatched_return_id,
        :dispatched_phase,
        :dispatched_at,
        :metadata,
        :next_run_at
      ]
    end

    update :begin_rollback_verify do
      require_atomic? false
      accept [:return_id, :attempt_count, :next_run_at, :metadata]
      change set_attribute(:dispatched_return_id, nil)
      change set_attribute(:dispatched_phase, nil)
      change set_attribute(:dispatched_at, nil)
    end

    update :begin_pre_backup do
      require_atomic? false
      accept [:return_id, :attempt_count, :next_run_at, :metadata]
      change fn changeset, _ctx -> set_started_at_once(changeset) end
      change transition_state(:pre_backup)
    end

    update :begin_executing do
      require_atomic? false
      accept [:return_id, :pre_revision_id, :attempt_count, :next_run_at, :metadata]
      change set_attribute(:dispatched_return_id, nil)
      change set_attribute(:dispatched_phase, nil)
      change set_attribute(:dispatched_at, nil)
      change fn changeset, _ctx -> set_started_at_once(changeset) end
      change transition_state(:executing)
    end

    update :begin_post_backup do
      require_atomic? false
      accept [:return_id, :attempt_count, :output_body, :redacted_trace, :next_run_at, :metadata]
      change set_attribute(:dispatched_return_id, nil)
      change set_attribute(:dispatched_phase, nil)
      change set_attribute(:dispatched_at, nil)
      change transition_state(:post_backup)
    end

    update :begin_verifying do
      require_atomic? false
      accept [:post_revision_id, :next_run_at, :metadata]
      change transition_state(:verifying)
    end

    update :complete do
      require_atomic? false
      accept [:post_revision_id, :output_body, :redacted_trace, :metadata]
      change set_attribute(:next_run_at, nil)
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:completed)
    end

    update :begin_rollback do
      require_atomic? false
      accept [:return_id, :attempt_count, :last_error, :next_run_at, :metadata]
      change set_attribute(:dispatched_return_id, nil)
      change set_attribute(:dispatched_phase, nil)
      change set_attribute(:dispatched_at, nil)
      change transition_state(:rolling_back)
    end

    update :mark_rolled_back do
      require_atomic? false
      accept [:post_revision_id, :redacted_trace, :metadata]
      change set_attribute(:next_run_at, nil)
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:rolled_back)
    end

    update :mark_rollback_failed do
      require_atomic? false
      accept [:reconciliation_snapshot_revision_id, :last_error, :redacted_trace, :metadata]
      change set_attribute(:next_run_at, nil)
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:rollback_failed)
    end

    update :mark_indeterminate do
      require_atomic? false
      accept [:reconciliation_snapshot_revision_id, :last_error, :redacted_trace, :metadata]
      change set_attribute(:next_run_at, nil)
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:indeterminate)
    end

    update :fail do
      require_atomic? false
      accept [:pre_revision_id, :last_error, :redacted_trace, :metadata]
      change set_attribute(:next_run_at, nil)
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:failed)
    end
  end

  defp set_started_at_once(changeset) do
    if is_nil(Ash.Changeset.get_attribute(changeset, :started_at)) do
      Ash.Changeset.force_change_attribute(changeset, :started_at, DateTime.utc_now())
    else
      changeset
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    action_with_permission(
      [:read, :by_id, :by_return_id, :for_execution, :for_execution_summary],
      @view_check
    )
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :execution_id, :uuid, allow_nil?: false, public?: true
    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :host, :string, allow_nil?: true, public?: true
    attribute :vendor_syntax, :string, allow_nil?: false, default: "cisco_ios", public?: true
    attribute :transport_used, :string, allow_nil?: true, public?: true
    attribute :config_format, :string, allow_nil?: true, public?: true
    attribute :rollback_paths, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :dispatched_return_id, :string, allow_nil?: true, public?: true
    attribute :dispatched_phase, :string, allow_nil?: true, public?: true
    attribute :dispatched_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :reconciliation_snapshot_revision_id, :uuid, allow_nil?: true, public?: true
    attribute :is_canary, :boolean, allow_nil?: false, default: false, public?: true

    attribute :state, :atom do
      allow_nil? false
      public? true
      default :pending

      constraints one_of: [
                    :pending,
                    :pre_backup,
                    :executing,
                    :post_backup,
                    :verifying,
                    :completed,
                    :rolling_back,
                    :rolled_back,
                    :rollback_failed,
                    :indeterminate,
                    :failed
                  ]
    end

    attribute :return_id, :string, allow_nil?: true, public?: true
    attribute :attempt_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :pre_revision_id, :uuid, allow_nil?: true, public?: true
    attribute :post_revision_id, :uuid, allow_nil?: true, public?: true

    attribute :output_body, :string do
      allow_nil? true
      public? true
      sensitive? true
      constraints allow_empty?: true, trim?: false
    end

    attribute :redacted_trace, :string, allow_nil?: true, public?: true
    attribute :last_error, :string, allow_nil?: true, public?: true
    attribute :next_run_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :started_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :completed_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  relationships do
    belongs_to :execution, ServiceRadar.NetworkConfig.NcmExecution do
      attribute_writable? true
      public? true
      define_attribute? false
      source_attribute :execution_id
    end
  end

  identities do
    identity :execution_device, [:execution_id, :device_uid]
    identity :unique_return_id, [:return_id]
  end
end
