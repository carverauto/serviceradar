defmodule ServiceRadar.SNMPProfiles.SNMPOIDConfig do
  @moduledoc """
  OID configuration for an SNMP target.

  An SNMPOIDConfig represents a single OID to poll from an SNMP target. Each
  OID config defines what data to collect and how to process it.

  ## Attributes

  - `oid`: The OID string (e.g., ".1.3.6.1.2.1.1.1.0")
  - `name`: Human-readable name (e.g., "sysDescr")
  - `data_type`: Expected data type (counter, gauge, boolean, bytes, string, float, timeticks)
  - `scale`: Scale factor to apply to the value (default 1.0)
  - `delta`: Whether to calculate rate of change between samples
  - `mode`: `:get` (default, one scalar) or `:walk` (subtree, one point per row)
  - `max_rows`: Walk only; row cap. Nil uses the agent default.
  - `walk_timeout_seconds`: Walk only; wall-clock bound. Nil uses the agent default.

  ## Data Types

  - `counter`: Monotonically increasing counter (e.g., ifInOctets)
  - `gauge`: Current value that can go up or down (e.g., CPU usage)
  - `boolean`: True/false value
  - `bytes`: Byte count
  - `string`: Text value
  - `float`: Floating point value
  - `timeticks`: Time value in hundredths of a second

  ## Delta Calculation

  For counter types, enable `delta: true` to report the rate of change between
  samples rather than the absolute value. This is useful for bandwidth metrics
  (bytes/sec) rather than total bytes.

  ## Usage

      SNMPOIDConfig
      |> Ash.Changeset.for_create(:create, %{
        oid: ".1.3.6.1.2.1.2.2.1.10",
        name: "ifInOctets",
        data_type: :counter,
        delta: true
      })
      |> Ash.Changeset.manage_relationship(:snmp_target, target, type: :append)
      |> Ash.create!()
  """

  use Ash.Resource,
    domain: ServiceRadar.SNMPProfiles,
    data_layer: AshPostgres.DataLayer,
    notifiers: [ServiceRadar.AgentConfig.DependencyNotifier],
    authorizers: [Ash.Policy.Authorizer]

  @oid_fields [:oid, :name, :data_type, :scale, :delta, :mode, :max_rows, :walk_timeout_seconds]

  postgres do
    table "snmp_oid_configs"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :snmp_target, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept @oid_fields

      argument :snmp_target_id, :uuid, allow_nil?: false

      change manage_relationship(:snmp_target_id, :snmp_target, type: :append)
    end

    update :update do
      accept @oid_fields
    end

    create :create_bulk do
      description "Create multiple OID configs at once"
      accept @oid_fields
      argument :snmp_target_id, :uuid, allow_nil?: false

      change manage_relationship(:snmp_target_id, :snmp_target, type: :append)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    admin_action_type([:create, :update, :destroy])
    read_all()
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :oid, :string do
      allow_nil? false
      public? true
      description "OID string (e.g., '.1.3.6.1.2.1.1.1.0')"
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      description "Human-readable name (e.g., 'sysDescr')"
    end

    attribute :data_type, :atom do
      allow_nil? false
      default :gauge
      public? true
      constraints one_of: [:counter, :gauge, :boolean, :bytes, :string, :float, :timeticks]
      description "Expected data type"
    end

    attribute :scale, :float do
      allow_nil? false
      default 1.0
      public? true
      description "Scale factor to apply to the value"
    end

    attribute :delta, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether to calculate rate of change between samples"
    end

    attribute :mode, :atom do
      allow_nil? false
      default :get
      public? true
      constraints one_of: [:get, :walk]
      description "Retrieval mode: get a scalar instance, or walk the OID subtree"
    end

    attribute :max_rows, :integer do
      allow_nil? true
      public? true
      constraints min: 1
      description "Walk only: maximum rows to collect from the subtree"
    end

    attribute :walk_timeout_seconds, :integer do
      allow_nil? true
      public? true
      constraints min: 1
      description "Walk only: wall-clock bound in seconds"
    end

    timestamps()
  end

  relationships do
    belongs_to :snmp_target, ServiceRadar.SNMPProfiles.SNMPTarget do
      allow_nil? false
    end
  end

  identities do
    identity :unique_oid_per_target, [:snmp_target_id, :oid]
  end

  @doc """
  The leading-dot spelling of a numeric OID, the only one the agent accepts.
  Any other value is returned unchanged.
  """
  @spec canonical_oid(term()) :: term()
  def canonical_oid(oid) when is_binary(oid) do
    case Regex.run(~r/\A\s*\.?(\d+(?:\.\d+)+)\s*\z/, oid) do
      [_, digits] -> "." <> digits
      nil -> oid
    end
  end

  def canonical_oid(oid), do: oid
end
