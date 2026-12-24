defmodule ServiceRadar.Camera.Source do
  @moduledoc """
  Normalized camera source inventory linked to a canonical device.

  ## Lifecycle

  A source is `:retired` when `retired_at` is set (with `retired_reason`
  `device_deleted`, `vendor_removed` or `operator_removed`, and `retired_by`),
  `:missing` when `missing_since` is set (complete vendor snapshots stopped
  reporting it), and `:active` otherwise (`lifecycle_state`). The `:retire`,
  `:mark_missing`, `:reactivate` and `:observe_retired` actions are the only
  application writers of those fields. Each writes only while the row still holds
  the lifecycle it was read with, and appends a
  `ServiceRadar.Camera.SourceLifecycleEvent` in its transaction. `:retire` also
  accepts a `vendor_removed` source, so a later device deletion takes precedence
  over the vendor omission. Soft-deleting a
  device retires its sources from a database trigger (see the
  `add_camera_source_lifecycle` migration). `ServiceRadar.Camera.Lifecycle` is
  the operator-facing API.

  Live inventory lists sources through `:viewable`, which leaves retired
  sources out and keeps missing ones. Retired sources are never deleted: the
  retained `(vendor, vendor_camera_id)` row is what keeps ingest from recreating
  a removed camera, and its recordings stay reachable until retention ends.

  ## Access

  Every read is limited to the cameras `ServiceRadar.Camera.Access` allows the
  caller: `devices.cameras.view` for the inventory actions, and
  `devices.cameras.recordings.view` for `:recorded`, which the recording surfaces
  use. `:removed` accepts either.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Camera.Changes.RecordLifecycleEvent
  alias ServiceRadar.Inventory.DeviceGroupMembership

  @view_permission "devices.cameras.view"
  @recordings_permission "devices.cameras.recordings.view"

  @retired_reasons ~w(device_deleted vendor_removed operator_removed)

  @mutable_fields [
    :device_uid,
    :display_name,
    :discovery_assignment_id,
    :assigned_agent_id,
    :assigned_gateway_id,
    :availability_status,
    :availability_reason,
    :last_activity_at,
    :last_event_at,
    :last_event_type,
    :last_event_message,
    :metadata
  ]

  postgres do
    table "camera_sources"
    repo ServiceRadar.Repo
    schema "platform"
  end

  code_interface do
    define :get_by_id, action: :by_id, args: [:id]
    define :list_for_device, action: :for_device, args: [:device_uid]
    define :create_source, action: :create
    define :update_source, action: :update
    define :upsert_source, action: :upsert
  end

  actions do
    # No destroy: a retired source is kept (see the moduledoc).
    defaults [:read]

    read :viewable do
      description "Camera sources every camera surface lists: retired ones are left out."
      filter expr(is_nil(retired_at))
      pagination offset?: true, keyset?: true, required?: false
    end

    read :removed do
      description "Retired camera sources, most recently retired first."
      filter expr(not is_nil(retired_at))
      prepare build(sort: [retired_at: :desc, id: :desc])
      pagination offset?: true, keyset?: true, required?: false
    end

    read :recorded do
      description """
      Camera sources whose recordings the caller may view. Retired ones are
      included: their recordings stay reachable until retention removes them.
      """

      pagination offset?: true, keyset?: true, required?: false
    end

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :for_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [inserted_at: :asc])
    end

    create :create do
      accept [
        :device_uid,
        :vendor,
        :vendor_camera_id,
        :display_name,
        :discovery_assignment_id,
        :assigned_agent_id,
        :assigned_gateway_id,
        :availability_status,
        :availability_reason,
        :last_activity_at,
        :last_event_at,
        :last_event_type,
        :last_event_message,
        :metadata
      ]
    end

    update :update do
      accept @mutable_fields
    end

    update :retire do
      argument :reason, :string, allow_nil?: false
      argument :changed_by, :string, allow_nil?: false
      argument :at, :utc_datetime_usec, allow_nil?: false

      validate one_of(:reason, @retired_reasons)

      validate one_of(:retired_reason, ["vendor_removed"]),
        message: "camera source is already retired"

      change set_attribute(:retired_reason, arg(:reason))
      change set_attribute(:retired_by, arg(:changed_by))
      change set_attribute(:retired_at, arg(:at))
      change set_attribute(:missing_since, nil)
      change RecordLifecycleEvent
    end

    update :mark_missing do
      argument :changed_by, :string, allow_nil?: false
      argument :at, :utc_datetime_usec, allow_nil?: false

      validate absent([:retired_at, :missing_since]),
        message: "only an active camera source can be marked missing"

      change set_attribute(:missing_since, arg(:at))
      change {RecordLifecycleEvent, reason: "snapshot_omitted"}
    end

    update :reactivate do
      argument :changed_by, :string, allow_nil?: false
      argument :reason, :string

      validate present([:retired_at, :missing_since], at_least: 1),
        message: "camera source is already active"

      change set_attribute(:retired_at, nil)
      change set_attribute(:retired_reason, nil)
      change set_attribute(:retired_by, nil)
      change set_attribute(:missing_since, nil)
      change set_attribute(:still_reported_at, nil)
      change RecordLifecycleEvent
    end

    update :observe_retired do
      description """
      A vendor still reports a retired camera: only the observation fields change,
      so the removed-cameras list can say that the vendor still reports it.
      """

      argument :changed_by, :string, allow_nil?: false
      argument :at, :utc_datetime_usec, allow_nil?: false

      validate present(:retired_at), message: "camera source is not retired"

      change set_attribute(:still_reported_at, arg(:at))
      change set_attribute(:last_activity_at, arg(:at))
      change {RecordLifecycleEvent, reason: "still_reported", only_first_observation: true}
    end

    create :upsert do
      upsert? true
      upsert_identity :unique_vendor_camera

      accept [
        :device_uid,
        :vendor,
        :vendor_camera_id,
        :display_name,
        :discovery_assignment_id,
        :assigned_agent_id,
        :assigned_gateway_id,
        :availability_status,
        :availability_reason,
        :last_activity_at,
        :last_event_at,
        :last_event_type,
        :last_event_message,
        :metadata,
        :ptz_capabilities,
        :sensor_kind
      ]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action([:read, :viewable, :by_id, :for_device]) do
      authorize_if camera_access(@view_permission, [])
    end

    policy action(:recorded) do
      authorize_if camera_access(@recordings_permission, [])
    end

    policy action(:removed) do
      authorize_if camera_access(@view_permission, [])
      authorize_if camera_access(@recordings_permission, [])
    end

    policy action_type([:create, :update]) do
      authorize_if actor_attribute_equals(:role, :system)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :vendor, :string do
      allow_nil? false
      public? true
    end

    attribute :vendor_camera_id, :string do
      allow_nil? false
      public? true
    end

    attribute :display_name, :string do
      public? true
    end

    # The plugin assignment whose host-stamped result last reported this camera
    # (`PluginResultProvenance`, never the plugin's own payload). A relay names it
    # so the agent can have that assignment resolve the stream address; Core holds
    # no address. The database clears it when the assignment is deleted.
    attribute :discovery_assignment_id, :uuid do
      public? true
    end

    attribute :assigned_agent_id, :string do
      public? true
    end

    attribute :assigned_gateway_id, :string do
      public? true
    end

    attribute :availability_status, :string do
      public? true
    end

    attribute :availability_reason, :string do
      public? true
    end

    attribute :last_activity_at, :utc_datetime_usec do
      public? true
    end

    attribute :last_event_at, :utc_datetime_usec do
      public? true
    end

    attribute :last_event_type, :string do
      public? true
    end

    attribute :last_event_message, :string do
      public? true
    end

    attribute :metadata, :map do
      allow_nil? false
      public? true
      default %{}
    end

    # See `ServiceRadar.Camera.PtzCapabilities`; only the inventory ingestor writes it.
    attribute :ptz_capabilities, :map do
      public? true
    end

    # Nil means that no plugin has reported a kind, and reads as a camera.
    attribute :sensor_kind, :atom do
      public? true
      constraints one_of: [:camera, :radar]
    end

    attribute :missing_since, :utc_datetime_usec do
      public? true
    end

    attribute :retired_at, :utc_datetime_usec do
      public? true
    end

    attribute :retired_reason, :string do
      public? true
    end

    attribute :retired_by, :string do
      public? true
    end

    # Set while the source is retired and its vendor still reports it.
    attribute :still_reported_at, :utc_datetime_usec do
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    has_many :stream_profiles, ServiceRadar.Camera.StreamProfile do
      destination_attribute :camera_source_id
      public? true
    end

    has_many :lifecycle_events, ServiceRadar.Camera.SourceLifecycleEvent do
      destination_attribute :camera_source_id
      public? true
    end

    belongs_to :device, ServiceRadar.Inventory.Device do
      source_attribute :device_uid
      destination_attribute :uid
      define_attribute? false
      public? true
    end

    # Joined on device_uid directly: the unique (device_uid, device_group_id)
    # index answers the access check for each camera, and a soft-deleted device
    # keeps its memberships, so its cameras' recordings keep their scope.
    has_many :device_group_memberships, DeviceGroupMembership do
      source_attribute :device_uid
      destination_attribute :device_uid
    end
  end

  calculations do
    calculate :lifecycle_state,
              :atom,
              expr(
                cond do
                  not is_nil(retired_at) -> :retired
                  not is_nil(missing_since) -> :missing
                  true -> :active
                end
              ) do
      constraints one_of: [:active, :missing, :retired]
      public? true
    end
  end

  identities do
    identity :unique_vendor_camera, [:vendor, :vendor_camera_id]
  end
end
