defmodule ServiceRadar.NetworkConfig.CompliancePack do
  @moduledoc """
  Declarative compliance policy pack evaluated against verbatim revisions or
  specific stanzas (`all` / `any` / `none`, `whole_line` / `literal` / `regex`).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Compliance
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @manage_check {ActorHasPermission, permission: "ncm.configs.restore"}

  postgres do
    table "network_config_compliance_packs"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names unique_name: "network_config_compliance_packs_name_uidx"
  end

  code_interface do
    define :create, action: :create
    define :seed, action: :seed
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
      accept [:name, :description, :vendor_syntaxes, :rules, :enabled]
      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_pack(changeset) end
    end

    create :seed do
      accept [:name, :description, :vendor_syntaxes, :rules, :enabled, :builtin]
      upsert? true
      upsert_identity :unique_name
      upsert_fields [:description, :vendor_syntaxes, :rules, :enabled, :builtin]
      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_pack(changeset) end
    end

    update :update do
      require_atomic? false
      accept [:description, :vendor_syntaxes, :rules, :enabled]
      change fn changeset, _ctx -> normalize_vendor_syntaxes(changeset) end
      validate fn changeset, _ctx -> validate_pack(changeset) end
    end
  end

  defp normalize_vendor_syntaxes(changeset) do
    case Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) do
      list when is_list(list) ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :vendor_syntaxes,
          ChasmCompiler.normalize_vendor_list(list)
        )

      _ ->
        changeset
    end
  end

  defp validate_pack(changeset) do
    rules = Ash.Changeset.get_attribute(changeset, :rules) || []
    syntaxes = Ash.Changeset.get_attribute(changeset, :vendor_syntaxes) || []

    case Compliance.validate_rules(rules) do
      :ok ->
        case Enum.find(syntaxes, &(not ChasmCompiler.supported_vendor?(&1))) do
          nil -> :ok
          bad -> {:error, field: :vendor_syntaxes, message: "unsupported vendor_syntax '#{bad}'"}
        end

      {:error, msg} ->
        {:error, field: :rules, message: msg}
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
