defmodule ServiceRadar.Camera.SourceLifecycleEvent do
  @moduledoc """
  Append-only log of camera source lifecycle transitions
  (`platform.camera_source_lifecycle_events`).

  Every `ServiceRadar.Camera.Source` lifecycle action (`:retire`, `:mark_missing`,
  `:reactivate`, and the first `:observe_retired` after a retirement) appends one
  row in its own transaction, through `ServiceRadar.Camera.Changes.RecordLifecycleEvent`.
  Device soft deletion appends its rows from the database trigger that retires the
  device's sources. There is no update or destroy action, and a
  `BEFORE UPDATE OR DELETE` trigger refuses any row change, so a retirement that is
  later undone still leaves its trace.
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @states [:active, :missing, :retired]

  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  postgres do
    table "camera_source_lifecycle_events"
    repo ServiceRadar.Repo
    schema "platform"
  end

  code_interface do
    define :list_for_source, action: :for_source, args: [:camera_source_id]
  end

  actions do
    defaults [:read]

    read :for_source do
      argument :camera_source_id, :uuid, allow_nil?: false
      filter expr(camera_source_id == ^arg(:camera_source_id))
      prepare build(sort: [occurred_at: :asc, id: :asc])
    end

    create :record do
      primary? true
      accept [:camera_source_id, :from_state, :to_state, :reason, :actor]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@devices_view_check)

    policy action_type(:create) do
      authorize_if actor_attribute_equals(:role, :system)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :camera_source_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :from_state, :atom do
      allow_nil? false
      public? true
      constraints one_of: @states
    end

    attribute :to_state, :atom do
      allow_nil? false
      public? true
      constraints one_of: @states
    end

    attribute :reason, :string do
      public? true
    end

    attribute :actor, :string do
      allow_nil? false
      public? true
      constraints min_length: 1
    end

    create_timestamp :occurred_at, public?: true
  end

  relationships do
    belongs_to :camera_source, Source do
      public? true
      define_attribute? false
      source_attribute :camera_source_id
    end
  end

  @doc "Camera source lifecycle states."
  @spec states() :: [atom()]
  def states, do: @states
end
