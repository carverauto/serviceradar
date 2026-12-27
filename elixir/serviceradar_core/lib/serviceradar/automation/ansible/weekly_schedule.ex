defmodule ServiceRadar.Automation.Ansible.WeeklySchedule do
  @moduledoc "A reviewed weekly delegation and its most recent operation."

  use Ash.Resource,
    domain: ServiceRadar.Automation.Ansible,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "ansible_weekly_delegations"
    schema "platform"
    repo ServiceRadar.Repo

    migration_types weekly: :string, confirmation: :string, state: :string
    migration_defaults id: "nil", inserted_at: "nil"
    identity_index_names active_schedule: "ansible_weekly_active_schedule_uidx"
    identity_wheres_to_sql active_schedule: "state IN ('armed','claimed')"

    references do
      reference :operation, ignore?: true
    end
  end

  actions do
    defaults [:read]

    create :arm do
      accept [:owner_id, :group_id, :playbook_id, :weekly, :confirmation, :next_at, :expires_at]
      change set_attribute(:state, "armed")
    end

    update :revoke do
      accept []
      change set_attribute(:state, "revoked")
    end

    update :claim do
      accept []
      filter expr(state == "armed")
      change set_attribute(:state, "claimed")
    end

    update :reserve do
      accept [:operation_id, :next_at]

      filter expr(
               state == "claimed" and
                 expires_at > fragment("clock_timestamp() AT TIME ZONE 'utc'") and
                 next_at <= fragment("clock_timestamp() AT TIME ZONE 'utc'") and
                 next_at >
                   fragment("(clock_timestamp() AT TIME ZONE 'utc') - interval '15 minutes'")
             )

      change set_attribute(:state, "armed")
    end

    update :pause do
      accept []
      filter expr(state in ["armed", "claimed"])
      change set_attribute(:state, "paused")
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([:read, :revoke]) do
      authorize_if expr(owner_id == ^actor(:id))
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :owner_id, :uuid, allow_nil?: false
    attribute :group_id, :uuid, allow_nil?: false
    attribute :playbook_id, :uuid, allow_nil?: false
    attribute :weekly, :string, allow_nil?: false
    attribute :confirmation, :string, allow_nil?: false, sensitive?: true
    attribute :state, :string, allow_nil?: false
    attribute :next_at, :utc_datetime_usec, allow_nil?: false
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
    attribute :operation_id, :uuid
    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :operation, ServiceRadar.Automation.Ansible.AutomationOperation do
      define_attribute? false
    end
  end

  identities do
    identity :active_schedule, [:owner_id, :group_id, :playbook_id, :weekly],
      where: expr(state in ["armed", "claimed"])
  end
end
