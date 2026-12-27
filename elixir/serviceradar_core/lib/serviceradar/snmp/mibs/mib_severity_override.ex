defmodule ServiceRadar.SNMP.Mibs.MibSeverityOverride do
  @moduledoc """
  Operator severity override for an SNMP notification OID. Takes precedence over
  both operator and shipped catalog severities at read/translation time.
  """

  use Ash.Resource,
    domain: ServiceRadar.SNMP.Mibs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "snmp.mibs.view"}
  @manage_check {ActorHasPermission, permission: "settings.snmp_mibs.manage"}

  @severities ["informational", "low", "medium", "high", "critical", "fatal"]

  postgres do
    table "snmp_mib_severity_overrides"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    check_constraints do
      check_constraint :severity, "snmp_mib_severity_overrides_valid_severity",
        message: "severity must be one of #{Enum.join(@severities, ", ")}"
    end
  end

  code_interface do
    define :list_all, action: :read
    define :by_oid, action: :by_oid, args: [:oid]
    define :upsert, action: :upsert
    define :destroy, action: :destroy
  end

  actions do
    defaults [:read, :destroy]

    read :by_oid do
      get? true
      argument :oid, :string, allow_nil?: false
      filter expr(oid == ^arg(:oid))
    end

    create :upsert do
      upsert? true
      upsert_identity :unique_oid

      upsert_fields [
        :severity,
        :module_name,
        :notification_name,
        :reason,
        :updated_by_id,
        :updated_at
      ]

      accept [:oid, :module_name, :notification_name, :severity, :reason, :updated_by_id]
    end
  end

  policies do
    bypass always() do
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action_type(:read) do
      authorize_if @view_check
    end

    policy action([:upsert, :destroy]) do
      authorize_if @manage_check
    end
  end

  validations do
    validate one_of(:severity, @severities)
  end

  attributes do
    uuid_primary_key :id

    attribute :oid, :string, allow_nil?: false, public?: true
    attribute :module_name, :string, allow_nil?: false, default: "", public?: true
    attribute :notification_name, :string, allow_nil?: false, default: "", public?: true

    attribute :severity, :string do
      allow_nil? false
      public? true
    end

    attribute :reason, :string, public?: true
    attribute :updated_by_id, :uuid, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_oid, [:oid]
  end

  @doc "Allowed OCSF notification severity names."
  @spec allowed_severities() :: [String.t()]
  def allowed_severities, do: @severities
end
