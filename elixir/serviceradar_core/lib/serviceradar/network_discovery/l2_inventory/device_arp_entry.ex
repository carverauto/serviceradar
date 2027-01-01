defmodule ServiceRadar.NetworkDiscovery.L2Inventory.DeviceArpEntry do
  @moduledoc """
  Persisted per-device ARP/NDP neighbor cache (`platform.device_arp_entries`).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkDiscovery,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 2_000

  postgres do
    table "device_arp_entries"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names arp_identity: "device_arp_entries_identity_uidx"
  end

  code_interface do
    define :by_device, action: :by_device, args: [:device_uid]
  end

  actions do
    defaults [:read]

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
    read_all()
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :device_uid, :string, allow_nil?: false, public?: true

    attribute :vrf, :string do
      allow_nil? false
      default "default"
      public? true
    end

    attribute :ip_address, :string, allow_nil?: false, public?: true

    attribute :ip_version, :integer do
      allow_nil? false
      default 4
      constraints min: 4, max: 6
      public? true
    end

    attribute :mac_address, :string, allow_nil?: false, public?: true
    attribute :if_index, :integer, public?: true

    attribute :if_name, :string do
      allow_nil? false
      default ""
      constraints allow_empty?: true, trim?: false
      public? true
    end

    attribute :vlan_id, :integer, public?: true

    attribute :entry_type, :string do
      allow_nil? false
      default "dynamic"
      public? true
    end

    attribute :last_seen_generation, :integer, allow_nil?: false, default: 0, public?: true
    attribute :observed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :arp_identity, [:device_uid, :vrf, :ip_address, :if_name]
  end
end
