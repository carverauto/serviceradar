defmodule ServiceRadar.NetworkDiscovery.L2Inventory.DeviceVlan do
  @moduledoc """
  Persisted per-device VLAN inventory (`platform.device_vlans`).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkDiscovery,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 2_000

  postgres do
    table "device_vlans"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names vlan_identity: "device_vlans_identity_uidx"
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
        :name,
        :status,
        :tagged_ports,
        :untagged_ports,
        :unique_mac_count,
        :last_seen_generation,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :vlan_identity

      upsert_fields [
        :name,
        :status,
        :tagged_ports,
        :untagged_ports,
        :unique_mac_count,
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
    attribute :vlan_id, :integer, allow_nil?: false, public?: true

    attribute :name, :string do
      allow_nil? false
      default ""
      constraints allow_empty?: true, trim?: false
      public? true
    end

    attribute :status, :string do
      allow_nil? false
      default "active"
      public? true
    end

    attribute :tagged_ports, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :untagged_ports, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :unique_mac_count, :integer, allow_nil?: false, default: 0, public?: true
    attribute :last_seen_generation, :integer, allow_nil?: false, default: 0, public?: true
    attribute :observed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :vlan_identity, [:device_uid, :vlan_id]
  end
end
