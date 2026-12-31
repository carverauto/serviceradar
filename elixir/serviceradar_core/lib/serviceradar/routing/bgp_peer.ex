defmodule ServiceRadar.Routing.BgpPeer do
  @moduledoc """
  Canonical BGP peer session state unified across BMP, gNMI, and SNMP
  (`platform.routing_bgp_peers`).

  Keyed uniquely by `(device_uid, vrf, peer_ip)` with deterministic source
  precedence `bmp > gnmi > snmp`.
  """

  use Ash.Resource,
    domain: ServiceRadar.Routing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 1_000

  postgres do
    table "routing_bgp_peers"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names peer_identity: "routing_bgp_peers_identity_uidx"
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
        :vrf,
        :peer_ip,
        :local_ip,
        :local_asn,
        :remote_asn,
        :remote_bgp_id,
        :state,
        :admin_status,
        :source,
        :address_families,
        :prefixes_received,
        :prefixes_accepted,
        :prefixes_advertised,
        :updates_in,
        :updates_out,
        :uptime_seconds,
        :last_error,
        :last_transition_at,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :peer_identity

      upsert_fields [
        :local_ip,
        :local_asn,
        :remote_asn,
        :remote_bgp_id,
        :state,
        :admin_status,
        :source,
        :address_families,
        :prefixes_received,
        :prefixes_accepted,
        :prefixes_advertised,
        :updates_in,
        :updates_out,
        :uptime_seconds,
        :last_error,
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

    attribute :vrf, :string do
      allow_nil? false
      default "default"
      public? true
    end

    attribute :peer_ip, :string do
      allow_nil? false
      public? true
    end

    attribute :local_ip, :string, public?: true
    attribute :local_asn, :integer, public?: true
    attribute :remote_asn, :integer, public?: true
    attribute :remote_bgp_id, :string, public?: true

    attribute :state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :admin_status, :string do
      allow_nil? false
      default "enabled"
      public? true
    end

    attribute :source, :string do
      allow_nil? false
      constraints match: ~r/^(bmp|gnmi|snmp)$/
      public? true
    end

    attribute :address_families, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :prefixes_received, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :prefixes_accepted, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :prefixes_advertised, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :updates_in, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :updates_out, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :uptime_seconds, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :last_error, :string, public?: true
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
    identity :peer_identity, [:device_uid, :vrf, :peer_ip]
  end
end
