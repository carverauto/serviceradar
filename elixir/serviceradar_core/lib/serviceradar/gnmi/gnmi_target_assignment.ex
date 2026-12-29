defmodule ServiceRadar.Gnmi.GnmiTargetAssignment do
  @moduledoc """
  Compiled desired-state and sync status record for one gNMI target device
  within a collector pool.
  """

  use Ash.Resource,
    domain: ServiceRadar.Gnmi,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @manage_check {ActorHasPermission, permission: "settings.networks.manage"}
  @read_devices_check {ActorHasPermission, permission: "devices.view"}

  @compiled_fields [
    :profile_id,
    :device_uid,
    :pool_id,
    :partition_id,
    :endpoint,
    :server_name,
    :tunnel_target_id,
    :connection_mode,
    :block_id,
    :revision,
    :enabled,
    :credential_secret_id,
    :credential_grant_id,
    :grant_expires_at,
    :sync_status,
    :last_update_at,
    :redacted_error
  ]

  postgres do
    table "gnmi_target_assignments"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :profile, on_delete: :delete
      reference :credential_secret, on_delete: :restrict
    end
  end

  code_interface do
    define :list, action: :read
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_pool_device, action: :by_pool_device, args: [:pool_id, :device_uid]
    define :list_for_device, action: :for_device, args: [:device_uid]
    define :list_for_pool, action: :for_pool, args: [:pool_id]
    define :upsert_compiled, action: :upsert_compiled
    define :record_sync_status, action: :record_sync_status
    define :cache_capabilities, action: :cache_capabilities
    define :delete_assignment, action: :destroy
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_pool_device do
      argument :pool_id, :string, allow_nil?: false
      argument :device_uid, :string, allow_nil?: false
      get? true
      filter expr(pool_id == ^arg(:pool_id) and device_uid == ^arg(:device_uid))
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [updated_at: :desc])
    end

    read :for_pool do
      argument :pool_id, :string, allow_nil?: false
      filter expr(pool_id == ^arg(:pool_id))
      prepare build(sort: [device_uid: :asc])
    end

    create :upsert_compiled do
      accept @compiled_fields
      upsert? true
      upsert_identity :unique_pool_device

      upsert_fields {:replace_all_except,
                     [:id, :inserted_at, :capabilities_cache, :last_puback_at, :gap_count]}
    end

    update :record_sync_status do
      accept [:sync_status, :last_update_at, :last_puback_at, :gap_count, :redacted_error]
    end

    update :cache_capabilities do
      accept [:capabilities_cache]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @manage_check
      authorize_if @read_devices_check
    end

    action_type_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :profile_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :pool_id, :string do
      allow_nil? false
      public? true
    end

    attribute :partition_id, :string do
      allow_nil? false
      default "default"
      public? true
    end

    attribute :endpoint, :string do
      allow_nil? false
      public? true
    end

    attribute :server_name, :string do
      allow_nil? true
      public? true
    end

    attribute :tunnel_target_id, :string do
      allow_nil? true
      public? true
    end

    attribute :connection_mode, :atom do
      allow_nil? false
      default :dial_in
      public? true
      constraints one_of: [:dial_in, :dial_out_grpctunnel]
    end

    attribute :block_id, :integer do
      allow_nil? false
      public? true
      constraints min: 0, max: 127
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :credential_secret_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :credential_grant_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :grant_expires_at, :utc_datetime do
      allow_nil? true
      public? true
    end

    attribute :sync_status, :atom do
      allow_nil? false
      default :pending
      public? true
      constraints one_of: [:pending, :synced, :failed, :disabled, :draining]
    end

    attribute :last_update_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :last_puback_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :gap_count, :integer do
      allow_nil? false
      default 0
      public? true
      constraints min: 0
    end

    attribute :redacted_error, :string do
      allow_nil? true
      public? true
    end

    attribute :capabilities_cache, :map do
      allow_nil? false
      default %{}
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :profile, ServiceRadar.Gnmi.GnmiProfile do
      allow_nil? false
      public? true
      define_attribute? false
      source_attribute :profile_id
      destination_attribute :id
    end

    belongs_to :credential_secret, ServiceRadar.Credentials.NetworkCredentialSecret do
      allow_nil? true
      public? true
      define_attribute? false
      source_attribute :credential_secret_id
      destination_attribute :id
    end
  end

  identities do
    identity :unique_pool_device, [:pool_id, :device_uid]
  end
end
