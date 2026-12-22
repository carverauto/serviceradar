defmodule ServiceRadar.Camera.CameraRecordingRule do
  @moduledoc """
  A rule that says which cameras are recorded, and how.

  `target_query` picks the cameras. Rules are read in order of `priority`, lowest
  first, and the first enabled rule that picks a camera decides. A camera with its
  own recording settings is not changed by any rule.

  A rule never names a recorder. Nothing reads these rules yet: saving one does
  not change what is recorded.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshPaperTrail.Resource],
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Camera.Changes.SetRecordingRuleFields
  alias ServiceRadar.Camera.RecordingRuleQuery
  alias ServiceRadar.Policies.Checks.ActorHasPermission
  alias ServiceRadar.Validations.TargetQuery

  @view_check {ActorHasPermission, permission: "settings.recording.view"}
  @manage_check {ActorHasPermission, permission: "settings.recording.manage"}
  # Held for the whole installation; a device group grant does not give it.
  @all_cameras_check {ActorHasPermission, permission: "devices.cameras.view"}

  @fields [
    :name,
    :enabled,
    :priority,
    :target_query,
    :action,
    :stream,
    :stream_name,
    :storage,
    :visual_index,
    :retention_mode,
    :retention_days
  ]

  postgres do
    table "camera_recording_rules"
    schema "platform"
    repo ServiceRadar.Repo

    identity_index_names unique_name: "camera_recording_rules_name_index",
                         unique_priority: "camera_recording_rules_priority_index"

    check_constraints do
      check_constraint :priority, "camera_recording_rules_priority_check",
        check: "priority >= 0",
        message: "must be 0 or more"

      check_constraint :action, "camera_recording_rules_fields_check",
        check: """
        CASE action
          WHEN 'do_not_record' THEN
            num_nonnulls(stream, stream_name, storage, visual_index, retention_mode, retention_days) = 0
          WHEN 'record' THEN
            num_nulls(stream, storage, visual_index, retention_mode) = 0 AND
            stream IN ('highest', 'lowest', 'named') AND
            (stream = 'named') = (stream_name IS NOT NULL) AND
            storage IN ('installation', 'local_and_archive', 'local_only') AND
            retention_mode IN ('installation', 'limited', 'unlimited') AND
            (retention_mode = 'limited') = (retention_days IS NOT NULL) AND
            COALESCE(retention_days BETWEEN 1 AND 3650, true)
          ELSE false
        END
        """,
        message: "does not fit the other fields of the rule"
    end
  end

  paper_trail do
    primary_key_type :uuid_v7
    table_name "camera_recording_rules_versions"
    reference_source? false
    mixin {ServiceRadar.Security.PaperTrailMixin, :mixin_with_audit_actor, []}
    change_tracking_mode :changes_only
    store_action_name? true
    store_action_inputs? true
    create_version_on_destroy? true
    ignore_attributes [:inserted_at, :updated_at]
  end

  code_interface do
    define :get_by_id, action: :by_id, args: [:id]
    define :list_in_order, action: :in_order
    define :create_rule, action: :create
    define :update_rule, action: :update
    define :destroy_rule, action: :destroy
  end

  actions do
    defaults [:read, :destroy]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :in_order do
      prepare build(sort: [priority: :asc])
    end

    create :create do
      primary? true
      accept @fields
    end

    update :update do
      primary? true
      accept @fields
      atomic_upgrade_with :read
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @view_check
      authorize_if @manage_check
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if @manage_check
    end

    # A rule acts on every camera, so its author must be able to see them all.
    policy action_type([:create, :update, :destroy]) do
      authorize_if @all_cameras_check
    end
  end

  changes do
    change SetRecordingRuleFields, on: [:create, :update]
  end

  validations do
    validate {TargetQuery,
              attribute: :target_query,
              required?: true,
              default_target: :cameras,
              validator: RecordingRuleQuery},
             on: [:create, :update]
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :priority, :integer do
      allow_nil? false
      public? true
      description "Position in the list. The lowest position wins."
      constraints min: 0
    end

    attribute :target_query, :string do
      allow_nil? false
      public? true
      description "SRQL over in:cameras that picks the cameras."
    end

    attribute :action, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:record, :do_not_record]
    end

    attribute :stream, :atom do
      public? true
      description "The stream to record: highest, lowest, or the one called stream_name."
      constraints one_of: [:highest, :lowest, :named]
    end

    attribute :stream_name, :string do
      public? true
      constraints max_length: 255
    end

    attribute :storage, :atom do
      public? true
      constraints one_of: [:installation, :local_and_archive, :local_only]
    end

    attribute :visual_index, :boolean, public?: true

    attribute :retention_mode, :atom do
      public? true
      constraints one_of: [:installation, :limited, :unlimited]
    end

    attribute :retention_days, :integer do
      public? true
      constraints min: 1, max: 3_650
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  identities do
    identity :unique_name, [:name]
    identity :unique_priority, [:priority]
  end
end
