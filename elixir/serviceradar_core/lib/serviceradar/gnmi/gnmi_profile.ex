defmodule ServiceRadar.Gnmi.GnmiProfile do
  @moduledoc """
  Admin-managed gNMI telemetry collection profile.

  Defines target SRQL selection, AI Fabric / GPU presets (`standard_interface`,
  `spectrum_x_roce`, `arista_sonic_optics`, or `custom`), mixed `SAMPLE` /
  `ON_CHANGE` subscriptions, `metric_mappings`, dial-in vs dial-out
  (`dial_out_grpctunnel`) transport settings, TLS mode, pool assignment, and
  optional direct credential / rule binding.
  """

  use Ash.Resource,
    domain: ServiceRadar.Gnmi,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Changes.AfterAction
  alias ServiceRadar.Gnmi.DesiredStateSync
  alias ServiceRadar.Gnmi.Presets
  alias ServiceRadar.Policies.Checks.ActorHasPermission
  alias ServiceRadar.Validations.TargetQuery

  @manage_check {ActorHasPermission, permission: "settings.networks.manage"}
  @read_devices_check {ActorHasPermission, permission: "devices.view"}

  @fields [
    :name,
    :description,
    :enabled,
    :priority,
    :preset,
    :target_query,
    :pool_id,
    :partition_id,
    :port,
    :connection_mode,
    :tls_mode,
    :require_alpn_h2,
    :ca_pem_ref,
    :server_name_override,
    :sample_interval_seconds,
    :heartbeat_interval_seconds,
    :max_in_flight,
    :subscriptions,
    :metric_mappings,
    :credential_secret_id,
    :credential_rule_id
  ]

  postgres do
    table "gnmi_profiles"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :credential_secret, on_delete: :restrict
      reference :credential_rule, on_delete: :restrict
    end
  end

  code_interface do
    define :list, action: :read
    define :list_enabled, action: :enabled_profiles
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_name, action: :by_name, args: [:name]
    define :create_profile, action: :create
    define :update_profile, action: :update
    define :delete_profile, action: :destroy
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_name do
      argument :name, :string, allow_nil?: false
      get? true
      filter expr(name == ^arg(:name))
    end

    read :enabled_profiles do
      filter expr(enabled == true)
      prepare build(sort: [priority: :asc, inserted_at: :asc])
    end

    create :create do
      accept @fields

      validate {TargetQuery, attribute: :target_query, required?: true}
      change &__MODULE__.apply_preset_defaults/2
      change &__MODULE__.validate_subscriptions_and_mappings/2
      change &__MODULE__.trigger_sync_after_action/2
    end

    update :update do
      accept @fields
      require_atomic? false

      validate {TargetQuery, attribute: :target_query, required?: true}
      change &__MODULE__.apply_preset_defaults/2
      change &__MODULE__.validate_subscriptions_and_mappings/2
      change &__MODULE__.bump_revision/2
      change &__MODULE__.trigger_sync_after_action/2
    end

    destroy :destroy do
      require_atomic? false
      change &__MODULE__.trigger_sync_after_action/2
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @manage_check
      authorize_if @read_devices_check
    end

    action_type_with_permission([:create, :update, :destroy], @manage_check)
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 120
    end

    attribute :description, :string do
      allow_nil? true
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :priority, :integer do
      allow_nil? false
      default 100
      public? true
      constraints min: 0
    end

    attribute :preset, :atom do
      allow_nil? false
      default :standard_interface
      public? true

      constraints one_of: [
                    :standard_interface,
                    :spectrum_x_roce,
                    :arista_sonic_optics,
                    :routing_control_plane,
                    :custom
                  ]
    end

    attribute :target_query, :string do
      allow_nil? false
      default "in:devices"
      public? true
    end

    attribute :pool_id, :string do
      allow_nil? false
      default "pool-core-01"
      public? true
      constraints min_length: 1, max_length: 128
    end

    attribute :partition_id, :string do
      allow_nil? false
      default "default"
      public? true
      constraints min_length: 1, max_length: 128
    end

    attribute :port, :integer do
      allow_nil? false
      default 6030
      public? true
      constraints min: 1, max: 65_535
    end

    attribute :connection_mode, :atom do
      allow_nil? false
      default :dial_in
      public? true
      constraints one_of: [:dial_in, :dial_out_grpctunnel]
    end

    attribute :tls_mode, :atom do
      allow_nil? false
      default :verified_tls
      public? true
      constraints one_of: [:verified_tls, :mtls, :skip_verify]
    end

    attribute :require_alpn_h2, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :ca_pem_ref, :string do
      allow_nil? false
      default "platform-trust-roots"
      public? true
    end

    attribute :server_name_override, :string do
      allow_nil? true
      public? true
    end

    attribute :sample_interval_seconds, :integer do
      allow_nil? false
      default 10
      public? true
      constraints min: 1, max: 3_600
    end

    attribute :heartbeat_interval_seconds, :integer do
      allow_nil? false
      default 60
      public? true
      constraints min: 1, max: 86_400
    end

    attribute :max_in_flight, :integer do
      allow_nil? false
      default 4
      public? true
      constraints min: 1, max: 256
    end

    attribute :subscriptions, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :metric_mappings, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :credential_secret_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :credential_rule_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :revision, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :credential_secret, ServiceRadar.Credentials.NetworkCredentialSecret do
      allow_nil? true
      public? true
      define_attribute? false
      source_attribute :credential_secret_id
      destination_attribute :id
    end

    belongs_to :credential_rule, ServiceRadar.Credentials.NetworkCredentialRule do
      allow_nil? true
      public? true
      define_attribute? false
      source_attribute :credential_rule_id
      destination_attribute :id
    end

    has_many :target_assignments, ServiceRadar.Gnmi.GnmiTargetAssignment do
      destination_attribute :profile_id
    end
  end

  identities do
    identity :unique_name, [:name]
  end

  @doc false
  def apply_preset_defaults(changeset, _context) do
    preset = Ash.Changeset.get_attribute(changeset, :preset) || :standard_interface
    sample_sec = Ash.Changeset.get_attribute(changeset, :sample_interval_seconds) || 10
    heartbeat_sec = Ash.Changeset.get_attribute(changeset, :heartbeat_interval_seconds) || 60

    preset_defaults =
      Presets.for_preset(preset,
        sample_interval_seconds: sample_sec,
        heartbeat_interval_seconds: heartbeat_sec
      )

    changeset =
      if empty_list?(Ash.Changeset.get_attribute(changeset, :subscriptions)) and
           preset != :custom do
        Ash.Changeset.change_attribute(changeset, :subscriptions, preset_defaults.subscriptions)
      else
        changeset
      end

    if empty_list?(Ash.Changeset.get_attribute(changeset, :metric_mappings)) and
         preset != :custom do
      Ash.Changeset.change_attribute(changeset, :metric_mappings, preset_defaults.metric_mappings)
    else
      changeset
    end
  end

  @doc false
  def validate_subscriptions_and_mappings(changeset, _context) do
    subscriptions = Ash.Changeset.get_attribute(changeset, :subscriptions) || []
    mappings = Ash.Changeset.get_attribute(changeset, :metric_mappings) || []

    changeset
    |> validate_subscriptions_list(:subscriptions, subscriptions)
    |> validate_mappings_list(:metric_mappings, mappings)
  end

  @doc false
  def bump_revision(changeset, _context) do
    current = (changeset.data && changeset.data.revision) || 1
    Ash.Changeset.force_change_attribute(changeset, :revision, current + 1)
  end

  @doc false
  def trigger_sync_after_action(changeset, _context) do
    AfterAction.after_action(changeset, fn _profile ->
      DesiredStateSync.reconcile()
    end)
  end

  @doc false
  def validate_subscriptions_list(changeset, field, subs) when is_list(subs) do
    invalid =
      Enum.find(subs, fn
        %{} = sub ->
          not present_string?(Map.get(sub, "path") || Map.get(sub, :path)) or
            (Map.get(sub, "mode") || Map.get(sub, :mode)) not in ["SAMPLE", "ON_CHANGE"]

        _other ->
          true
      end)

    if invalid do
      Ash.Changeset.add_error(changeset,
        field: field,
        message: "each subscription must specify a non-empty path and mode (SAMPLE or ON_CHANGE)"
      )
    else
      changeset
    end
  end

  @doc false
  def validate_mappings_list(changeset, field, mappings) when is_list(mappings) do
    invalid =
      Enum.find(mappings, fn
        %{} = mapping ->
          signal = Map.get(mapping, "signal") || Map.get(mapping, :signal) || "metric"
          pattern = Map.get(mapping, "gnmi_path_pattern") || Map.get(mapping, :gnmi_path_pattern)

          not present_string?(pattern) or signal not in ["metric", "ocsf_event"]

        _other ->
          true
      end)

    if invalid do
      Ash.Changeset.add_error(changeset,
        field: field,
        message:
          "each metric mapping must specify gnmi_path_pattern and signal (metric or ocsf_event)"
      )
    else
      changeset
    end
  end

  defp empty_list?(nil), do: true
  defp empty_list?([]), do: true
  defp empty_list?(_), do: false

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_), do: false
end
