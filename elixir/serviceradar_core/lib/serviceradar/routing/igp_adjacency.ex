defmodule ServiceRadar.Routing.IgpAdjacency do
  @moduledoc """
  IS-IS, OSPF, and OSPFv3 neighbor adjacency state
  (`platform.routing_igp_adjacencies`).
  """

  use Ash.Resource,
    domain: ServiceRadar.Routing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 1_000

  postgres do
    table "routing_igp_adjacencies"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names adjacency_identity: "routing_igp_adjacencies_identity_uidx"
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
        :protocol,
        :level_or_area,
        :interface_name,
        :neighbor_id,
        :neighbor_ip,
        :neighbor_system_name,
        :state,
        :uptime_seconds,
        :metric,
        :source,
        :last_transition_at,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :adjacency_identity

      upsert_fields [
        :neighbor_ip,
        :neighbor_system_name,
        :state,
        :uptime_seconds,
        :metric,
        :source,
        :last_transition_at,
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

    attribute :protocol, :string do
      allow_nil? false
      constraints match: ~r/^(isis|ospf|ospfv3)$/
      public? true
    end

    attribute :level_or_area, :string do
      allow_nil? false
      default ""
      constraints allow_empty?: true, trim?: false
      public? true
    end

    attribute :interface_name, :string do
      allow_nil? false
      default ""
      constraints allow_empty?: true, trim?: false
      public? true
    end

    attribute :neighbor_id, :string do
      allow_nil? false
      public? true
    end

    attribute :neighbor_ip, :string, public?: true
    attribute :neighbor_system_name, :string, public?: true

    attribute :state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :uptime_seconds, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :metric, :integer, public?: true

    attribute :source, :string do
      allow_nil? false
      default "snmp"
      constraints match: ~r/^(gnmi|snmp)$/
      public? true
    end

    attribute :last_transition_at, :utc_datetime_usec, public?: true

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
    identity :adjacency_identity, [
      :device_uid,
      :protocol,
      :level_or_area,
      :interface_name,
      :neighbor_id
    ]
  end
end
