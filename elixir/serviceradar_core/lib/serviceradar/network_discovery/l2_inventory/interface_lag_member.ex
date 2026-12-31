defmodule ServiceRadar.NetworkDiscovery.L2Inventory.InterfaceLagMember do
  @moduledoc """
  Persisted LAG / Port-Channel membership (`platform.interface_lag_members`).
  """

  use Ash.Resource,
    domain: ServiceRadar.NetworkDiscovery,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 2_000

  postgres do
    table "interface_lag_members"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names lag_member_identity: "interface_lag_members_identity_uidx"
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
        :lag_if_index,
        :lag_if_name,
        :member_if_index,
        :member_if_name,
        :lacp_state,
        :oper_state,
        :source,
        :last_seen_generation,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :lag_member_identity

      upsert_fields [
        :lag_if_index,
        :member_if_index,
        :lacp_state,
        :oper_state,
        :source,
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
    attribute :lag_if_index, :integer, public?: true
    attribute :lag_if_name, :string, allow_nil?: false, public?: true
    attribute :member_if_index, :integer, public?: true
    attribute :member_if_name, :string, allow_nil?: false, public?: true

    attribute :lacp_state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :oper_state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :source, :string do
      allow_nil? false
      default "snmp"
      public? true
    end

    attribute :last_seen_generation, :integer, allow_nil?: false, default: 0, public?: true
    attribute :observed_at, :utc_datetime_usec, allow_nil?: false, public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :lag_member_identity, [:device_uid, :lag_if_name, :member_if_name]
  end
end
