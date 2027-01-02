defmodule ServiceRadar.NetworkConfig.DeviceGnmiCapability do
  @moduledoc """
  Durable NCM gNMI capability probe record and independent control-plane
  configuration eligibility (`unverified`, `read_verified`, `write_enabled`)
  for a device.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @diag_check {ActorHasPermission, permission: "ncm.diagnostics.run"}
  @restore_check {ActorHasPermission, permission: "ncm.configs.restore"}

  postgres do
    table "ncm_device_gnmi_capabilities"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names unique_device: "ncm_device_gnmi_capabilities_device_uid_uidx"
  end

  code_interface do
    define :get_by_device, action: :by_device, args: [:device_uid]
    define :upsert_probe, action: :upsert_probe
    define :set_write_enabled, action: :set_write_enabled
  end

  actions do
    defaults [:read]

    read :by_device do
      argument :device_uid, :string, allow_nil?: false
      get? true
      filter expr(device_uid == ^arg(:device_uid))
    end

    create :upsert_probe do
      accept [
        :device_uid,
        :endpoint,
        :port,
        :gnmi_version,
        :supported_encodings,
        :supported_models,
        :probe_status,
        :config_eligibility,
        :read_verified,
        :write_enabled,
        :verified_origin,
        :verified_paths,
        :last_error,
        :probed_at
      ]

      upsert? true
      upsert_identity :unique_device

      upsert_fields [
        :endpoint,
        :port,
        :gnmi_version,
        :supported_encodings,
        :supported_models,
        :probe_status,
        :config_eligibility,
        :read_verified,
        :write_enabled,
        :verified_origin,
        :verified_paths,
        :last_error,
        :probed_at
      ]
    end

    update :set_write_enabled do
      accept [:write_enabled, :config_eligibility]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([:read, :by_device]) do
      authorize_if @view_check
      authorize_if @restore_check
    end

    action_with_permission([:upsert_probe], @diag_check)
    action_with_permission([:set_write_enabled], @restore_check)
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :endpoint, :string, allow_nil?: true, public?: true
    attribute :port, :integer, allow_nil?: true, public?: true
    attribute :gnmi_version, :string, allow_nil?: true, public?: true

    attribute :supported_encodings, {:array, :string},
      allow_nil?: false,
      default: [],
      public?: true

    attribute :supported_models, {:array, :map}, allow_nil?: false, default: [], public?: true
    attribute :probe_status, :string, allow_nil?: false, default: "unprobed", public?: true

    attribute :config_eligibility, :string,
      allow_nil?: false,
      default: "unverified",
      public?: true

    attribute :read_verified, :boolean, allow_nil?: false, default: false, public?: true
    attribute :write_enabled, :boolean, allow_nil?: false, default: false, public?: true

    attribute :verified_origin, :string,
      allow_nil?: true,
      constraints: [allow_empty?: true, trim?: false],
      public?: true

    attribute :verified_paths, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :last_error, :string, allow_nil?: true, public?: true
    attribute :probed_at, :utc_datetime_usec, allow_nil?: true, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :unique_device, [:device_uid]
  end
end
