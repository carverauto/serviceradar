defmodule ServiceRadar.SNMP.Mibs.MibUpload do
  @moduledoc """
  Tracks operator-uploaded MIB module bundles, compile reports, activation
  state, and rollback lineage.
  """

  use Ash.Resource,
    domain: ServiceRadar.SNMP.Mibs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @manage_check {ServiceRadar.Policies.Checks.ActorHasPermission,
                 permission: "settings.snmp_mibs.manage"}

  postgres do
    table "snmp_mib_uploads"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    check_constraints do
      check_constraint :status, "snmp_mib_uploads_valid_status",
        message: "invalid MIB upload status"
    end
  end

  code_interface do
    define :create, action: :create
    define :list_recent, action: :list_recent
    define :by_id, action: :by_id, args: [:id]
    define :mark_compiled, action: :mark_compiled
    define :mark_failed, action: :mark_failed
    define :activate, action: :activate
    define :supersede, action: :supersede
    define :mark_removed, action: :mark_removed
  end

  actions do
    defaults [:read]

    read :list_recent do
      prepare build(sort: [inserted_at: :desc], limit: 100)
    end

    read :by_id do
      get? true
      argument :id, :uuid, allow_nil?: false
      filter expr(id == ^arg(:id))
    end

    create :create do
      accept [
        :filename,
        :sha256,
        :version,
        :files,
        :uploaded_by_id,
        :status
      ]
    end

    update :mark_compiled do
      accept [
        :module_count,
        :oid_count,
        :catalog_sha256,
        :catalog_byte_size,
        :report,
        :findings_summary
      ]

      change set_attribute(:status, "compiled")
      change set_attribute(:error_message, nil)
    end

    update :mark_failed do
      accept [:error_message, :report, :findings_summary]
      change set_attribute(:status, "failed")
    end

    update :activate do
      accept []
      change set_attribute(:status, "active")
      change atomic_update(:activated_at, expr(now()))
    end

    update :supersede do
      accept []
      change set_attribute(:status, "superseded")
    end

    update :mark_removed do
      accept []
      change set_attribute(:status, "removed")
    end
  end

  policies do
    bypass always() do
      authorize_if actor_attribute_equals(:role, :system)
    end

    policy action([:read, :list_recent, :by_id]) do
      authorize_if @manage_check
    end

    policy action([:create, :mark_compiled, :mark_failed, :activate, :supersede, :mark_removed]) do
      authorize_if @manage_check
    end
  end

  validations do
    validate one_of(:status, ["pending", "compiled", "active", "superseded", "failed", "removed"])
  end

  attributes do
    uuid_primary_key :id

    attribute :filename, :string, allow_nil?: false, public?: true
    attribute :sha256, :string, allow_nil?: false, public?: true

    attribute :status, :string do
      allow_nil? false
      default "pending"
      public? true
    end

    attribute :version, :integer, allow_nil?: false, default: 1, public?: true
    attribute :module_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :oid_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :catalog_sha256, :string, public?: true
    attribute :catalog_byte_size, :integer, allow_nil?: false, default: 0, public?: true
    attribute :report, :map, allow_nil?: false, default: %{}, public?: true
    attribute :findings_summary, :map, allow_nil?: false, default: %{}, public?: true
    attribute :files, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :uploaded_by_id, :uuid, public?: true
    attribute :activated_at, :utc_datetime_usec, public?: true
    attribute :error_message, :string, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end
end
