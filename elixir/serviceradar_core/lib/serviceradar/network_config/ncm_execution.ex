defmodule ServiceRadar.NetworkConfig.NcmExecution do
  @moduledoc """
  DBOS-style durable fleet rollout record for NCM Command Scripts, Diagnostics,
  backups, and rollbacks.

  Uses:
  - `AshStateMachine`: `:pending -> :awaiting_approval -> :running -> :paused -> :completed | :failed | :cancelled`
  - `AshPaperTrail.Resource`: append-only audit trail (excluding encrypted/secret runtime variables)
  - `AshCloak`: encrypts `secret_variables` JSON in flight via `ServiceRadar.Vault`
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStateMachine, AshPaperTrail.Resource, AshCloak],
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false

  alias ServiceRadar.NetworkConfig.Checks.ExecutionKindPermission
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @restore_check {ActorHasPermission, permission: "ncm.configs.restore"}

  @public_fields [
    :id,
    :kind,
    :state,
    :script_id,
    :diagnostic_id,
    :restore_revision_id,
    :target_query,
    :vendor_syntax,
    :runtime_variables,
    :canary_count,
    :max_concurrency,
    :rollback_on_failure,
    :requested_by_actor_id,
    :approved_by_actor_id,
    :approved_at,
    :started_at,
    :completed_at,
    :error_summary,
    :metadata,
    :inserted_at,
    :updated_at
  ]

  postgres do
    table "ncm_executions"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  state_machine do
    initial_states [:pending, :awaiting_approval]
    default_initial_state :pending
    state_attribute :state

    transitions do
      transition :request_approval, from: :pending, to: :awaiting_approval
      transition :approve, from: :awaiting_approval, to: :running
      transition :start, from: [:pending, :paused], to: :running
      transition :pause, from: :running, to: :paused
      transition :complete, from: [:running, :paused], to: :completed
      transition :fail, from: [:pending, :awaiting_approval, :running, :paused], to: :failed
      transition :cancel, from: [:pending, :awaiting_approval, :running, :paused], to: :cancelled
    end
  end

  paper_trail do
    primary_key_type :uuid_v7
    table_name "ncm_execution_versions"
    mixin {ServiceRadar.Credentials.PaperTrailMixin, :cascade_versions_with_audit_actor, []}
    change_tracking_mode :changes_only
    store_action_name? true
    store_action_inputs? false
    create_version_on_destroy? false
    # Never record secret runtime variables (plaintext or ciphertext) in audit versions.
    ignore_attributes [:inserted_at, :updated_at, :secret_variables, :encrypted_secret_variables]
  end

  cloak do
    vault(ServiceRadar.Vault)
    attributes([:secret_variables])
  end

  code_interface do
    define :create, action: :create
    define :get_by_id, action: :by_id, args: [:id]
    define :list_recent, action: :recent
    define :request_approval, action: :request_approval
    define :approve, action: :approve
    define :start_execution, action: :start
    define :pause, action: :pause
    define :complete, action: :complete
    define :fail, action: :fail
    define :cancel, action: :cancel
  end

  actions do
    read :read do
      primary? true
      prepare build(select: @public_fields)
    end

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
      prepare build(select: @public_fields)
    end

    read :recent do
      prepare build(sort: [inserted_at: :desc], limit: 100, select: @public_fields)
    end

    create :create do
      accept [
        :kind,
        :state,
        :script_id,
        :diagnostic_id,
        :restore_revision_id,
        :target_query,
        :vendor_syntax,
        :runtime_variables,
        :secret_variables,
        :canary_count,
        :max_concurrency,
        :rollback_on_failure,
        :requested_by_actor_id,
        :metadata
      ]
    end

    update :request_approval do
      require_atomic? false
      change transition_state(:awaiting_approval)
    end

    update :approve do
      require_atomic? false
      accept [:approved_by_actor_id]
      change set_attribute(:approved_at, &DateTime.utc_now/0)
      change fn changeset, _ctx -> set_started_at_once(changeset) end
      change transition_state(:running)
    end

    update :start do
      require_atomic? false
      change fn changeset, _ctx -> set_started_at_once(changeset) end
      change transition_state(:running)
    end

    update :pause do
      require_atomic? false
      change transition_state(:paused)
    end

    update :complete do
      require_atomic? false
      accept [:error_summary]
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:completed)
    end

    update :fail do
      require_atomic? false
      accept [:error_summary]
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:failed)
    end

    update :cancel do
      require_atomic? false
      accept [:error_summary]
      change set_attribute(:completed_at, &DateTime.utc_now/0)
      change transition_state(:cancelled)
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
    action_with_permission([:read, :by_id, :recent], @view_check)
    action_with_permission([:approve], @restore_check)

    policy action([:create, :pause, :start, :cancel]) do
      authorize_if ExecutionKindPermission
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:script, :diagnostic, :backup, :restore]
    end

    attribute :state, :atom do
      allow_nil? false
      public? true
      default :pending

      constraints one_of: [
                    :pending,
                    :awaiting_approval,
                    :running,
                    :paused,
                    :completed,
                    :failed,
                    :cancelled
                  ]
    end

    attribute :script_id, :uuid, allow_nil?: true, public?: true
    attribute :diagnostic_id, :uuid, allow_nil?: true, public?: true
    attribute :restore_revision_id, :uuid, allow_nil?: true, public?: true
    attribute :target_query, :string, allow_nil?: false, public?: true
    attribute :vendor_syntax, :string, allow_nil?: true, public?: true
    attribute :runtime_variables, :map, allow_nil?: false, default: %{}, public?: true

    # Encrypted at rest/in flight by AshCloak into encrypted_secret_variables.
    attribute :secret_variables, :binary do
      allow_nil? true
      public? false
      sensitive? true
    end

    attribute :canary_count, :integer, allow_nil?: false, default: 1, public?: true
    attribute :max_concurrency, :integer, allow_nil?: false, default: 4, public?: true
    attribute :rollback_on_failure, :boolean, allow_nil?: false, default: false, public?: true
    attribute :requested_by_actor_id, :uuid, allow_nil?: true, public?: true
    attribute :approved_by_actor_id, :uuid, allow_nil?: true, public?: true
    attribute :approved_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :started_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :completed_at, :utc_datetime_usec, allow_nil?: true, public?: true
    attribute :error_summary, :string, allow_nil?: true, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  relationships do
    has_many :targets, ServiceRadar.NetworkConfig.NcmExecutionTarget do
      destination_attribute :execution_id
    end
  end
end
