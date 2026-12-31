defmodule ServiceRadar.NetworkConfig.Revision do
  @moduledoc """
  Content-addressed verbatim running or startup config for a canonical device.

  Keyed by `(device_uid, config_kind, content_hash)` where `content_hash` is
  computed over a volatile-header-normalized view while `body` remains 100%
  verbatim and unaltered so rollbacks never break AAA/SNMP/BGP/TACACS/local
  secrets. Access is gated behind `ncm.configs.view` (plus system bypass) and
  `body` is marked `sensitive? true` so `inspect/1` and AshAdmin redact it.
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkConfig,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @view_check {ActorHasPermission, permission: "ncm.configs.view"}
  @write_check {ActorHasPermission, permission: "ncm.diagnostics.run"}

  postgres do
    table "network_config_revisions"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names device_kind_content_hash:
                           "network_config_revisions_device_kind_hash_uidx"
  end

  code_interface do
    define :create, action: :create
    define :get_by_id, action: :by_id, args: [:id]
    define :touch_verified, action: :touch_verified
    define :latest_for_device, action: :latest_for_device, args: [:device_uid]

    define :latest_for_device_and_kind,
      action: :latest_for_device_and_kind,
      args: [:device_uid, :config_kind]

    define :list_for_device, action: :for_device, args: [:device_uid]
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    create :create do
      accept [
        :device_uid,
        :source,
        :config_kind,
        :retrieved_at,
        :last_verified_at,
        :content_hash,
        :body,
        :parser_version,
        :vendor_syntax,
        :stanza_count
      ]

      upsert? true
      upsert_identity :device_kind_content_hash
      # Preserve original retrieved_at on deduplicated rollbacks (A -> B -> A).
      upsert_fields [:last_verified_at, :stanza_count, :vendor_syntax]
    end

    update :touch_verified do
      accept [:last_verified_at]
    end

    read :latest_for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid) and config_kind == :running)
      prepare build(sort: [retrieved_at: :desc], limit: 1)
    end

    read :latest_for_device_and_kind do
      argument :device_uid, :string, allow_nil?: false

      argument :config_kind, :atom,
        allow_nil?: false,
        constraints: [one_of: [:running, :startup]]

      filter expr(device_uid == ^arg(:device_uid) and config_kind == ^arg(:config_kind))
      prepare build(sort: [retrieved_at: :desc], limit: 1)
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [retrieved_at: :desc], limit: 100)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_with_permission([:create, :touch_verified], @write_check)

    action_with_permission(
      [:read, :by_id, :latest_for_device, :latest_for_device_and_kind, :for_device],
      @view_check
    )
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :source, :string do
      allow_nil? false
      public? true
    end

    attribute :config_kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:running, :startup]
    end

    attribute :retrieved_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :last_verified_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    attribute :content_hash, :string do
      allow_nil? false
      public? true
    end

    attribute :body, :string do
      allow_nil? false
      public? true
      sensitive? true
      constraints allow_empty?: true, trim?: false
    end

    attribute :parser_version, :string do
      allow_nil? false
      default "network_config_v2"
      public? true
    end

    attribute :vendor_syntax, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :stanza_count, :integer do
      allow_nil? false
      default 0
      public? true
    end

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :device_kind_content_hash, [:device_uid, :config_kind, :content_hash]
  end
end
