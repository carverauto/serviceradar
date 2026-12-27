defmodule ServiceRadar.SNMP.Mibs.MibCatalog do
  @moduledoc """
  Metadata row for a compiled SNMP MIB catalog (`shipped` or `operator` layer).
  """

  use Ash.Resource,
    domain: ServiceRadar.SNMP.Mibs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "snmp.mibs.view"}
  @manage_check {ActorHasPermission, permission: "settings.snmp_mibs.manage"}

  postgres do
    table "snmp_mib_catalogs"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    check_constraints do
      check_constraint :layer, "snmp_mib_catalogs_valid_layer",
        message: "layer must be shipped or operator"

      check_constraint :status, "snmp_mib_catalogs_valid_status",
        message: "status must be staged, active, superseded, or failed"
    end
  end

  code_interface do
    define :create, action: :create
    define :active_for_layer, action: :active_for_layer, args: [:layer]
    define :list_active, action: :list_active
    define :by_id, action: :by_id, args: [:id]
    define :activate, action: :activate
    define :supersede, action: :supersede
  end

  actions do
    defaults [:read]

    read :active_for_layer do
      get? true
      argument :layer, :string, allow_nil?: false
      filter expr(is_active == true and layer == ^arg(:layer))
    end

    read :list_active do
      filter expr(is_active == true)
    end

    read :by_id do
      get? true
      argument :id, :uuid, allow_nil?: false
      filter expr(id == ^arg(:id))
    end

    create :create do
      accept [
        :layer,
        :version,
        :sha256,
        :detail_sha256,
        :module_count,
        :oid_count,
        :byte_size,
        :status,
        :is_active,
        :metadata,
        :activated_at
      ]
    end

    update :activate do
      accept [:metadata]
      change set_attribute(:is_active, true)
      change set_attribute(:status, "active")
      change atomic_update(:activated_at, expr(now()))
    end

    update :supersede do
      accept []
      change set_attribute(:is_active, false)
      change set_attribute(:status, "superseded")
    end
  end

  policies do
    bypass always() do
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action_type(:read) do
      authorize_if @view_check
    end

    policy action([:create, :activate, :supersede]) do
      authorize_if @manage_check
    end
  end

  validations do
    validate one_of(:layer, ["shipped", "operator"])
    validate one_of(:status, ["staged", "active", "superseded", "failed"])
  end

  attributes do
    uuid_primary_key :id

    attribute :layer, :string do
      allow_nil? false
      public? true
    end

    attribute :version, :string do
      allow_nil? false
      public? true
    end

    attribute :sha256, :string do
      allow_nil? false
      public? true
    end

    attribute :detail_sha256, :string, public?: true
    attribute :module_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :oid_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :byte_size, :integer, allow_nil?: false, default: 0, public?: true

    attribute :status, :string do
      allow_nil? false
      default "staged"
      public? true
    end

    attribute :is_active, :boolean, allow_nil?: false, default: false, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true
    attribute :activated_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    has_many :modules, ServiceRadar.SNMP.Mibs.MibModule, destination_attribute: :catalog_id
    has_many :objects, ServiceRadar.SNMP.Mibs.MibObject, destination_attribute: :catalog_id
  end
end
