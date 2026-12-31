defmodule ServiceRadar.NetworkDiscovery.L2Inventory.DeviceFdbEntry do
  @moduledoc """
  Persisted per-device FDB/MAC forwarding table (`platform.device_fdb_entries`).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkDiscovery,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 2_000

  postgres do
    table "device_fdb_entries"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names fdb_identity: "device_fdb_entries_identity_uidx"
  end

  code_interface do
    define :upsert, action: :upsert
    define :by_device, action: :by_device, args: [:device_uid]
  end

  actions do
    defaults [:read]

    create :upsert do
      accept [
        :device_uid,
        :vlan_id,
        :mac_address,
        :if_index,
        :if_name,
        :bridge_port,
        :entry_status,
        :last_seen_generation,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :fdb_identity

      upsert_fields [
        :if_index,
        :bridge_port,
        :entry_status,
        :last_seen_generation,
        :observed_at,
        :metadata
      ]
    end

    read :by_device do
      argument :device_uid, :string, allow_nil?: false

      pagination keyset?: true,
                 default_limit: 200,
                 max_page_size: @max_page_size,
                 required?: false

      filter expr(device_uid == ^arg(:device_uid))
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    operator_action_type(:create)
    read_all()
  end

  attributes do
    uuid_primary_key :id

    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :vlan_id, :integer, allow_nil?: false, default: 0, public?: true
    attribute :mac_address, :string, allow_nil?: false, public?: true
    attribute :if_index, :integer, public?: true
    attribute :if_name, :string, allow_nil?: false, public?: true
    attribute :bridge_port, :integer, public?: true

    attribute :entry_status, :string do
      allow_nil? false
      default "learned"
      public? true
    end

    attribute :last_seen_generation, :integer, allow_nil?: false, default: 0, public?: true
    attribute :observed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :fdb_identity, [:device_uid, :vlan_id, :mac_address, :if_name]
  end
end
