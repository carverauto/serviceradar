defmodule ServiceRadar.Webhooks.Endpoint do
  @moduledoc "Operator-managed GitHub endpoint. Signing keys remain in the credential inventory."
  use Ash.Resource,
    domain: ServiceRadar.Integrations,
    notifiers: [ServiceRadar.AgentConfig.DependencyNotifier],
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @settings [
    :name,
    :enabled,
    :organizations,
    :repositories,
    :cidrs,
    :subscriptions,
    :rate_limit,
    :max_bytes
  ]
  @manage {ActorHasPermission, permission: "settings.webhooks.manage"}

  postgres do
    table "webhook_endpoints"
    schema "platform"
    repo ServiceRadar.Repo
    migrate? false

    references do
      reference :credential, on_delete: :restrict
      reference :retiring, on_delete: :restrict
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [:external_base, :credential_id | @settings]
    end

    create :create_edge do
      accept [:assignment_id, :external_base, :credential_id | @settings]
      validate present([:assignment_id, :external_base])
    end

    update :update do
      accept @settings
    end

    update :rotate do
      accept [:credential_id]
      change atomic_update(:retiring_id, expr(credential_id))
      change atomic_update(:retire_at, expr(datetime_add(now(), 15, :minute)))
    end

    update :finish_rotation do
      accept []
      change set_attribute(:retiring_id, nil)
      change set_attribute(:retire_at, nil)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if {ActorHasPermission, permission: "settings.webhooks.view"}
      authorize_if @manage
    end

    action_type_with_permission([:create, :update, :destroy], @manage)

    policy action(:create_edge) do
      authorize_if {ActorHasPermission, permission: "settings.plugins.manage"}
    end

    policy action([:create, :create_edge, :rotate, :finish_rotation]) do
      authorize_if {ActorHasPermission, permission: "settings.credentials.manage"}
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :assignment_id, :uuid
    attribute :applied_revision, :string
    attribute :applied_at, :utc_datetime_usec
    attribute :pinged_at, :utc_datetime_usec
    attribute :external_base, :string
    attribute :name, :string, allow_nil?: false, constraints: [max_length: 100]
    attribute :enabled, :boolean, default: false, allow_nil?: false
    attribute :credential_id, :uuid, allow_nil?: false
    attribute :retiring_id, :uuid
    attribute :retire_at, :utc_datetime_usec
    attribute :organizations, {:array, :string}, allow_nil?: false, default: []
    attribute :repositories, {:array, :string}, allow_nil?: false, default: []
    attribute :cidrs, {:array, :string}, allow_nil?: false, default: []

    attribute :subscriptions, {:array, :string},
      allow_nil?: false,
      constraints: [
        min_length: 1,
        items: [match: ~r/\A(deployment_status|workflow_run|release|push|pull_request)\z/]
      ]

    attribute :rate_limit, :integer,
      default: 120,
      allow_nil?: false,
      constraints: [min: 1, max: 10_000]

    attribute :max_bytes, :integer,
      default: 1_048_576,
      allow_nil?: false,
      constraints: [min: 1, max: 4_194_304]

    timestamps()
  end

  relationships do
    belongs_to :credential, NetworkCredentialSecret do
      define_attribute? false
    end

    belongs_to :retiring, NetworkCredentialSecret do
      define_attribute? false
    end
  end
end
