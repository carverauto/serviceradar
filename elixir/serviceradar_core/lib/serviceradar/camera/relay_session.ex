defmodule ServiceRadar.Camera.RelaySession do
  @moduledoc """
  Persistent control-plane relay session for a live camera view.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshStateMachine]

  import Ash.Expr

  alias ServiceRadar.Camera.RelayTermination

  @create_fields [
    :camera_source_id,
    :stream_profile_id,
    :agent_id,
    :gateway_id,
    :lease_expires_at,
    :requested_by
  ]

  postgres do
    table "camera_relay_sessions"
    repo ServiceRadar.Repo

    # Preserve the committed SQL column default; Ash generates UUIDv7 in Elixir on :create.
    migration_defaults id: ~s[fragment("gen_random_uuid()")]
    schema "platform"
  end

  state_machine do
    initial_states [:requested]
    default_initial_state :requested
    state_attribute :status

    transitions do
      transition :mark_opening, from: :requested, to: :opening
      transition :activate, from: [:requested, :opening], to: :active
      transition :request_close, from: [:requested, :opening, :active], to: :closing
      transition :mark_closed, from: [:requested, :opening, :active, :closing], to: :closed
      transition :fail, from: [:requested, :opening, :active, :closing], to: :failed
    end
  end

  code_interface do
    define :get_by_id, action: :by_id, args: [:id]

    define :list_live_for_source_profile,
      action: :live_for_source_profile,
      args: [:camera_source_id, :stream_profile_id]

    define :list_stale_for_reap,
      action: :stale_for_reap,
      args: [:lease_cutoff, :unleased_cutoff]

    define :list_live_for_retired_sources,
      action: :live_for_retired_sources,
      args: [{:optional, :camera_source_id}]

    define :create_session, action: :create
    define :mark_opening, action: :mark_opening
    define :activate, action: :activate
    define :renew_lease, action: :renew_lease
    define :request_close, action: :request_close
    define :mark_closed, action: :mark_closed
    define :fail_session, action: :fail
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
      prepare build(load: [:termination_kind])
    end

    read :live_for_source_profile do
      description """
      Live edge pulls for a camera source + stream profile.

      One Membrane pipeline should back many viewers; this action finds sessions
      that can still be attached instead of opening another agent relay.
      """

      argument :camera_source_id, :uuid, allow_nil?: false
      argument :stream_profile_id, :uuid, allow_nil?: false

      filter expr(
               camera_source_id == ^arg(:camera_source_id) and
                 stream_profile_id == ^arg(:stream_profile_id) and
                 status in [:requested, :opening, :active]
             )

      prepare build(sort: [updated_at: :desc], load: [:termination_kind])
    end

    read :stale_for_reap do
      description """
      Non-terminal sessions whose edge pull can no longer be live.

      A live pull renews `lease_expires_at` on every media heartbeat, so a lease
      that lapsed before `lease_cutoff` means the media plane stopped without
      reporting a close. Rows that never received a lease are judged by age
      instead.
      """

      argument :lease_cutoff, :utc_datetime_usec, allow_nil?: false
      argument :unleased_cutoff, :utc_datetime_usec, allow_nil?: false

      filter expr(
               status in [:requested, :opening, :active, :closing] and
                 ((not is_nil(lease_expires_at) and lease_expires_at < ^arg(:lease_cutoff)) or
                    (is_nil(lease_expires_at) and inserted_at < ^arg(:unleased_cutoff)))
             )

      prepare build(sort: [inserted_at: :asc])
    end

    read :live_for_retired_sources do
      description """
      Live edge pulls of retired camera sources, optionally of one source.
      `ServiceRadar.Camera.RetiredSourceRelays` force-closes them.
      """

      argument :camera_source_id, :uuid, allow_nil?: true

      filter expr(
               status in [:requested, :opening, :active] and
                 not is_nil(camera_source.retired_at) and
                 (is_nil(^arg(:camera_source_id)) or camera_source_id == ^arg(:camera_source_id))
             )

      prepare build(sort: [inserted_at: :asc])
    end

    create :create do
      accept @create_fields
    end

    update :mark_opening do
      accept [:command_id, :lease_token, :lease_expires_at]

      change transition_state(:opening)
      change set_attribute(:opened_at, &DateTime.utc_now/0)
    end

    update :activate do
      accept [:media_ingest_id, :source_incarnation_id, :lease_expires_at, :viewer_count]

      change transition_state(:active)
      change set_attribute(:activated_at, &DateTime.utc_now/0)
    end

    update :renew_lease do
      accept [:lease_expires_at, :viewer_count]
    end

    update :request_close do
      accept [:close_reason]

      change transition_state(:closing)
      change set_attribute(:close_command_id, &Ash.UUIDv7.generate/0)
      change set_attribute(:close_requested_at, &DateTime.utc_now/0)
    end

    update :mark_closed do
      accept [:close_reason, :viewer_count]

      change transition_state(:closed)
      change set_attribute(:closed_at, &DateTime.utc_now/0)
    end

    update :fail do
      accept [:failure_reason, :close_reason, :viewer_count]

      change transition_state(:failed)
      change set_attribute(:closed_at, &DateTime.utc_now/0)
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(camera_access("devices.cameras.view"))

    policy action_type([:create, :update, :destroy]) do
      authorize_if actor_attribute_equals(:role, :system)
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :camera_source_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :stream_profile_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :agent_id, :string do
      allow_nil? false
      public? true
    end

    attribute :gateway_id, :string do
      allow_nil? false
      public? true
    end

    attribute :status, :atom do
      allow_nil? false
      public? true

      constraints one_of: [:requested, :opening, :active, :closing, :closed, :failed]
      default :requested
    end

    attribute :command_id, :uuid do
      public? true
    end

    attribute :close_command_id, :uuid do
      description "Stop operation reserved with the closing transition; nil for legacy sessions"
      public? true
    end

    attribute :lease_token, :string do
      public? true
    end

    attribute :lease_expires_at, :utc_datetime_usec do
      public? true
    end

    attribute :source_incarnation_id, :uuid do
      description "Agent camera runtime bound at activation; nil means unknown legacy identity"
      public? true
    end

    attribute :media_ingest_id, :string do
      public? true
    end

    attribute :viewer_count, :integer do
      allow_nil? false
      public? true
      default 0
    end

    attribute :requested_by, :string do
      public? true
    end

    attribute :close_reason, :string do
      public? true
    end

    attribute :failure_reason, :string do
      public? true
    end

    attribute :opened_at, :utc_datetime_usec do
      public? true
    end

    attribute :activated_at, :utc_datetime_usec do
      public? true
    end

    attribute :close_requested_at, :utc_datetime_usec do
      public? true
    end

    attribute :closed_at, :utc_datetime_usec do
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :camera_source, ServiceRadar.Camera.Source do
      allow_nil? false
      public? true
      source_attribute :camera_source_id
      destination_attribute :id
      define_attribute? false
    end

    belongs_to :stream_profile, ServiceRadar.Camera.StreamProfile do
      allow_nil? false
      public? true
      source_attribute :stream_profile_id
      destination_attribute :id
      define_attribute? false
    end
  end

  calculations do
    calculate :termination_kind, :string, fn records, _opts ->
      Enum.map(records, &RelayTermination.kind_string/1)
    end
  end
end
