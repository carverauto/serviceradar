defmodule ServiceRadar.Accounting.BillingPortMember do
  @moduledoc """
  Member interface belonging to a traffic billing account.
  """

  use Ash.Resource,
    domain: ServiceRadar.Accounting,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "accounting.view"}
  @manage_check {ActorHasPermission, permission: "accounting.manage"}

  postgres do
    table "billing_port_members"
    repo ServiceRadar.Repo
    schema "platform"
  end

  actions do
    defaults [:read, :destroy]

    read :by_account do
      argument :billing_account_id, :uuid, allow_nil?: false
      filter expr(billing_account_id == ^arg(:billing_account_id))
    end

    create :create do
      accept [
        :billing_account_id,
        :device_uid,
        :interface_uid,
        :if_index,
        :label,
        :capacity_bps,
        :active
      ]

      validate {ServiceRadar.Accounting.Validations.PortMemberIdentity, []}
    end

    update :update do
      accept [:if_index, :label, :capacity_bps, :active]
      validate {ServiceRadar.Accounting.Validations.PortMemberIdentity, []}
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@view_check)
    action_type_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :billing_account_id, :uuid, allow_nil?: false, public?: true
    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :interface_uid, :string, allow_nil?: false, public?: true
    attribute :if_index, :integer, public?: true
    attribute :label, :string, public?: true
    attribute :capacity_bps, :integer, public?: true
    attribute :active, :boolean, allow_nil?: false, default: true, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :billing_account, ServiceRadar.Accounting.BillingAccount do
      source_attribute :billing_account_id
      define_attribute? false
    end
  end

  identities do
    identity :unique_account_port, [:billing_account_id, :device_uid, :interface_uid]
  end
end
