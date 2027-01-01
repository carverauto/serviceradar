defmodule ServiceRadar.NetworkConfig.ComplianceResult do
  @moduledoc """
  Per-device compliance verdict recorded for a `(pack_id, revision_id)` pair.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}

  postgres do
    table "network_config_compliance_results"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names pack_revision: "network_config_compliance_results_pack_rev_uidx"
  end

  code_interface do
    define :record, action: :record
    define :list_for_device, action: :for_device, args: [:device_uid]
    define :list_for_revision, action: :for_revision, args: [:revision_id]
  end

  actions do
    defaults [:read]

    create :record do
      accept [
        :pack_id,
        :pack_name,
        :device_uid,
        :revision_id,
        :status,
        :passed_count,
        :failed_count,
        :findings,
        :evaluated_at
      ]

      upsert? true
      upsert_identity :pack_revision
      upsert_fields [:status, :passed_count, :failed_count, :findings, :evaluated_at]
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [evaluated_at: :desc], limit: 100)
    end

    read :for_revision do
      argument :revision_id, :uuid, allow_nil?: false
      filter expr(revision_id == ^arg(:revision_id))
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:read, :for_device, :for_revision], @view_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :pack_id, :uuid, allow_nil?: false, public?: true
    attribute :pack_name, :string, allow_nil?: false, public?: true
    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :revision_id, :uuid, allow_nil?: false, public?: true

    attribute :status, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:compliant, :non_compliant]
    end

    attribute :passed_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :failed_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :findings, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :evaluated_at, :utc_datetime_usec, allow_nil?: false, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :pack_revision, [:pack_id, :revision_id]
  end
end
