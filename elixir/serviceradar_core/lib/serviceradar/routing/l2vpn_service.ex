defmodule ServiceRadar.Routing.L2vpnService do
  @moduledoc """
  VPLS, VPWS, SPBM, and VRF transport service inventory
  (`platform.routing_l2vpn_services`).
  """

  use Ash.Resource,
    domain: ServiceRadar.Routing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 1_000

  postgres do
    table "routing_l2vpn_services"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names service_identity: "routing_l2vpn_services_identity_uidx"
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
        :service_type,
        :service_name,
        :service_id,
        :vrf_rd,
        :oper_state,
        :admin_state,
        :pe_count,
        :attachment_circuits,
        :mac_fdb_count,
        :mac_fdb_limit,
        :source,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :service_identity

      upsert_fields [
        :service_id,
        :vrf_rd,
        :oper_state,
        :admin_state,
        :pe_count,
        :attachment_circuits,
        :mac_fdb_count,
        :mac_fdb_limit,
        :source,
        :observed_at,
        :metadata
      ]
    end

    read :by_device do
      argument :device_uid, :string, allow_nil?: false

      pagination keyset?: true,
                 default_limit: 100,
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

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :service_type, :string do
      allow_nil? false
      constraints match: ~r/^(vpls|vpws|spbm|vrf)$/
      public? true
    end

    attribute :service_name, :string do
      allow_nil? false
      public? true
    end

    attribute :service_id, :string, public?: true
    attribute :vrf_rd, :string, public?: true

    attribute :oper_state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :admin_state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :pe_count, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :attachment_circuits, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :mac_fdb_count, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :mac_fdb_limit, :integer, public?: true

    attribute :source, :string do
      allow_nil? false
      default "snmp"
      constraints match: ~r/^(gnmi|snmp)$/
      public? true
    end

    attribute :observed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :metadata, :map do
      allow_nil? false
      default %{}
      public? true
    end

    create_timestamp :inserted_at, type: :utc_datetime_usec
    update_timestamp :updated_at, type: :utc_datetime_usec
  end

  identities do
    identity :service_identity, [:device_uid, :service_type, :service_name]
  end
end
