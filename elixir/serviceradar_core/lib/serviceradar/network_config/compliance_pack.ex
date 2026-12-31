defmodule ServiceRadar.NetworkConfig.CompliancePack do
  @moduledoc """
  Declarative compliance policy pack evaluated against verbatim revisions or
  specific stanzas (`all` / `any` / `none`, `whole_line` / `literal` / `regex`).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @manage_check {ActorHasPermission, permission: "ncm.configs.restore"}

  postgres do
    table "network_config_compliance_packs"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false
  end

  code_interface do
    define :create, action: :create
    define :update, action: :update
    define :get_by_id, action: :by_id, args: [:id]
    define :list_enabled, action: :enabled
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :enabled do
      filter expr(enabled == true)
    end

    create :create do
      accept [:name, :description, :vendor_syntaxes, :rules, :enabled, :builtin]
      upsert? true
      upsert_identity :unique_name
      upsert_fields [:description, :vendor_syntaxes, :rules, :enabled]
    end

    update :update do
      accept [:description, :vendor_syntaxes, :rules, :enabled]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :by_id, :enabled], @view_check)
    action_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string, allow_nil?: false, public?: true
    attribute :description, :string, allow_nil?: true, public?: true
    attribute :vendor_syntaxes, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :rules, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :enabled, :boolean, allow_nil?: false, default: true, public?: true
    attribute :builtin, :boolean, allow_nil?: false, default: false, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_name, [:name]
  end
end
