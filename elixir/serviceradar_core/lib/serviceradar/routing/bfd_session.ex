defmodule ServiceRadar.Routing.BfdSession do
  @moduledoc """
  BFD session state and flapping detection telemetry
  (`platform.routing_bfd_sessions`).
  """

  use Ash.Resource,
    domain: ServiceRadar.Routing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @max_page_size 1_000

  postgres do
    table "routing_bfd_sessions"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    identity_index_names session_identity: "routing_bfd_sessions_identity_uidx"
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
        :local_ip,
        :remote_ip,
        :interface_name,
        :local_disc,
        :remote_disc,
        :state,
        :diagnostic,
        :min_tx_ms,
        :min_rx_ms,
        :detect_multiplier,
        :flaps_1h,
        :flaps_24h,
        :is_flapping,
        :source,
        :last_transition_at,
        :observed_at,
        :metadata
      ]

      upsert? true
      upsert_identity :session_identity

      upsert_fields [
        :local_disc,
        :remote_disc,
        :state,
        :diagnostic,
        :min_tx_ms,
        :min_rx_ms,
        :detect_multiplier,
        :flaps_1h,
        :flaps_24h,
        :is_flapping,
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

    attribute :vrf, :string do
      allow_nil? false
      default "default"
      public? true
    end

    attribute :local_ip, :string do
      allow_nil? false
      default ""
      constraints allow_empty?: true, trim?: false
      public? true
    end

    attribute :remote_ip, :string do
      allow_nil? false
      public? true
    end

    attribute :interface_name, :string do
      allow_nil? false
      default ""
      constraints allow_empty?: true, trim?: false
      public? true
    end

    attribute :local_disc, :integer, public?: true
    attribute :remote_disc, :integer, public?: true

    attribute :state, :string do
      allow_nil? false
      default "unknown"
      public? true
    end

    attribute :diagnostic, :string, public?: true
    attribute :min_tx_ms, :integer, public?: true
    attribute :min_rx_ms, :integer, public?: true
    attribute :detect_multiplier, :integer, public?: true

    attribute :flaps_1h, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :flaps_24h, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :is_flapping, :boolean do
      allow_nil? false
      default false
      public? true
    end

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
    identity :session_identity, [:device_uid, :vrf, :local_ip, :remote_ip, :interface_name]
  end
end
