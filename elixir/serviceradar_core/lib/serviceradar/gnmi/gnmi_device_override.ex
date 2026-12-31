defmodule ServiceRadar.Gnmi.GnmiDeviceOverride do
  @moduledoc """
  Per-device gNMI collection override (`platform.gnmi_device_overrides`).

  Supports both:
  - `:standalone` — enables gNMI collection on a device even when no fleet-wide
    `GnmiProfile` matches it.
  - `:override` — layers interval, transport, preset, additive subscription/mapping,
    interface scoping, or pause (`enabled: false`) overrides on top of a matching
    fleet `GnmiProfile` without editing the fleet profile.

  Credentials are referenced exclusively through
  `platform.network_credential_secrets` / `platform.network_credential_rules`
  with `on_delete: :restrict`.
  """

  use Ash.Resource,
    domain: ServiceRadar.Gnmi,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Changes.AfterAction
  alias ServiceRadar.Gnmi.DesiredStateSync
  alias ServiceRadar.Gnmi.GnmiProfile
  alias ServiceRadar.Gnmi.GnmiTargetAssignment
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  require Ash.Query

  @manage_check {ActorHasPermission, permission: "settings.networks.manage"}
  @read_devices_check {ActorHasPermission, permission: "devices.view"}

  @update_fields [
    :mode,
    :enabled,
    :preset,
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
    :extra_subscriptions,
    :extra_metric_mappings,
    :interface_scope_mode,
    :credential_secret_id,
    :credential_rule_id
  ]

  @create_fields [:device_uid | @update_fields]

  postgres do
    table "gnmi_device_overrides"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :credential_secret, on_delete: :restrict
      reference :credential_rule, on_delete: :restrict
    end
  end

  code_interface do
    define :list, action: :read
    define :get_by_id, action: :by_id, args: [:id]
    define :get_by_device_uid, action: :by_device_uid, args: [:device_uid]
    define :create_override, action: :create
    define :update_override, action: :update
    define :delete_override, action: :destroy
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_device_uid do
      argument :device_uid, :string, allow_nil?: false
      get? true
      filter expr(device_uid == ^arg(:device_uid))
    end

    create :create do
      accept @create_fields

      change &__MODULE__.validate_extra_subscriptions_and_mappings/2
      change &__MODULE__.trigger_sync_after_action/2
    end

    update :update do
      accept @update_fields
      require_atomic? false

      change &__MODULE__.validate_extra_subscriptions_and_mappings/2
      change &__MODULE__.bump_revision/2
      change &__MODULE__.trigger_sync_after_action/2
    end

    destroy :destroy do
      require_atomic? false

      change &__MODULE__.cleanup_standalone_assignments/2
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

    attribute :device_uid, :string do
      allow_nil? false
      public? true
      constraints min_length: 1
    end

    attribute :mode, :atom do
      allow_nil? false
      default :override
      public? true
      constraints one_of: [:override, :standalone]
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :preset, :atom do
      allow_nil? true
      public? true

      constraints one_of: [
                    :standard_interface,
                    :spectrum_x_roce,
                    :arista_sonic_optics,
                    :routing_control_plane,
                    :custom
                  ]
    end

    attribute :pool_id, :string do
      allow_nil? true
      public? true
      constraints min_length: 1, max_length: 128
    end

    attribute :partition_id, :string do
      allow_nil? true
      public? true
      constraints min_length: 1, max_length: 128
    end

    attribute :port, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 65_535
    end

    attribute :connection_mode, :atom do
      allow_nil? true
      public? true
      constraints one_of: [:dial_in, :dial_out_grpctunnel]
    end

    attribute :tls_mode, :atom do
      allow_nil? true
      public? true
      constraints one_of: [:verified_tls, :mtls, :skip_verify]
    end

    attribute :require_alpn_h2, :boolean do
      allow_nil? true
      public? true
    end

    attribute :ca_pem_ref, :string do
      allow_nil? true
      public? true
    end

    attribute :server_name_override, :string do
      allow_nil? true
      public? true
    end

    attribute :sample_interval_seconds, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 3_600
    end

    attribute :heartbeat_interval_seconds, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 86_400
    end

    attribute :max_in_flight, :integer do
      allow_nil? true
      public? true
      constraints min: 1, max: 256
    end

    attribute :extra_subscriptions, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :extra_metric_mappings, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    attribute :interface_scope_mode, :atom do
      allow_nil? false
      default :all
      public? true
      constraints one_of: [:all, :selected]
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

    has_many :target_assignments, GnmiTargetAssignment do
      destination_attribute :override_id
    end
  end

  identities do
    identity :unique_device_uid, [:device_uid]
  end

  @doc false
  def validate_extra_subscriptions_and_mappings(changeset, _context) do
    subscriptions = Ash.Changeset.get_attribute(changeset, :extra_subscriptions) || []
    mappings = Ash.Changeset.get_attribute(changeset, :extra_metric_mappings) || []

    changeset
    |> GnmiProfile.validate_subscriptions_list(:extra_subscriptions, subscriptions)
    |> GnmiProfile.validate_mappings_list(:extra_metric_mappings, mappings)
  end

  @doc false
  def bump_revision(changeset, _context) do
    current = (changeset.data && changeset.data.revision) || 1
    Ash.Changeset.force_change_attribute(changeset, :revision, current + 1)
  end

  @doc false
  def cleanup_standalone_assignments(changeset, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      override_id = changeset.data.id
      actor = SystemActor.system(:gnmi_device_override_destroy)

      # Standalone assignments have profile_id = NULL, so ON DELETE SET NULL on
      # override_id would violate gnmi_target_assignments_source_present. Delete
      # standalone rows explicitly in the same transaction before the DELETE runs.
      GnmiTargetAssignment
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> Ash.Query.filter(override_id == ^override_id and is_nil(profile_id))
      |> Ash.bulk_destroy(:destroy, %{}, actor: actor, return_errors?: true)
      |> case do
        %Ash.BulkResult{status: :success} ->
          changeset

        %Ash.BulkResult{errors: errors} ->
          Ash.Changeset.add_error(changeset,
            field: :id,
            message: "failed to clean up standalone target assignments: #{inspect(errors)}"
          )
      end
    end)
  end

  @doc false
  def trigger_sync_after_action(changeset, _context) do
    if changeset.context[:skip_desired_state_sync] == true do
      changeset
    else
      AfterAction.after_action(changeset, fn override ->
        if is_binary(override.device_uid) and override.device_uid != "" do
          DesiredStateSync.reconcile_device_async(override.device_uid)
        end
      end)
    end
  end
end
