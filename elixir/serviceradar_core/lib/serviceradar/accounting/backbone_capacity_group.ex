defmodule ServiceRadar.Accounting.BackboneCapacityGroup do
  @moduledoc """
  Multi-port aggregated backbone capacity group for stacked throughput graphs
  and combined Now/Avg/Max/95th/Total summary tables.
  """

  use Ash.Resource,
    domain: ServiceRadar.Accounting,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "accounting.view"}
  @manage_check {ActorHasPermission, permission: "accounting.manage"}

  postgres do
    table "backbone_capacity_groups"
    repo ServiceRadar.Repo
    schema "platform"
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      get_by [:id]
    end

    create :create do
      accept [:name, :description, :members, :metadata]
      validate {__MODULE__.Validations.MembersPorts, []}
    end

    update :update do
      accept [:name, :description, :members, :metadata]
      validate {__MODULE__.Validations.MembersPorts, []}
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

    attribute :name, :string, allow_nil?: false, public?: true
    attribute :description, :string, public?: true
    attribute :members, :map, allow_nil?: false, default: %{"ports" => []}, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_name, [:name]
  end
end
