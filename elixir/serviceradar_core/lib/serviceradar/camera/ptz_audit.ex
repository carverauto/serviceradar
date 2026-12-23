defmodule ServiceRadar.Camera.PtzAudit do
  @moduledoc """
  Append-only record of who moved a camera (`platform.camera_ptz_audits`).

  One row for each time control was taken (`:control_taken`), each press of a
  direction or zoom control (`:movement`, with its start, end, strongest speeds
  and why it stopped), each preset (`:preset`), each release
  (`:control_released`) and each refusal (`:refused`). `reason` holds the stop
  reason, the release reason or the refusal class.

  There is no update action, and a `BEFORE UPDATE OR DELETE` trigger refuses
  updates and any delete within 90 days. `:prune` removes older rows
  (`ServiceRadar.Camera.PtzAuditPruneWorker`).
  """

  use Ash.Resource,
    domain: ServiceRadar.Camera,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @event_kinds [:control_taken, :movement, :preset, :control_released, :refused]

  postgres do
    table "camera_ptz_audits"
    repo ServiceRadar.Repo
    schema "platform"

    references do
      reference :camera_source, on_delete: :restrict, name: "camera_ptz_audits_camera_source_fkey"
    end

    check_constraints do
      check_constraint :event_kind, "camera_ptz_audits_valid",
        message: "is missing a field its event kind needs"
    end
  end

  code_interface do
    define :list_for_camera, action: :for_camera, args: [:camera_source_id]
  end

  actions do
    defaults [:read]

    read :for_camera do
      argument :camera_source_id, :uuid, allow_nil?: false
      filter expr(camera_source_id == ^arg(:camera_source_id))
      prepare build(sort: [inserted_at: :asc, id: :asc])
    end

    create :record do
      primary? true

      accept [
        :camera_source_id,
        :session_id,
        :event_kind,
        :actor_id,
        :started_at,
        :ended_at,
        :pan,
        :tilt,
        :zoom,
        :preset_id,
        :preset_name,
        :reason
      ]
    end

    destroy :prune
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if {ActorHasPermission, permission: "settings.audit.view"}
    end

    policy action_type([:create, :destroy]) do
      forbid_if always()
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :camera_source_id, :uuid, allow_nil?: false, public?: true
    attribute :session_id, :uuid, public?: true

    attribute :event_kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @event_kinds
    end

    attribute :actor_id, :string, allow_nil?: false, public?: true
    attribute :started_at, :utc_datetime_usec, public?: true
    attribute :ended_at, :utc_datetime_usec, public?: true
    attribute :pan, :integer, public?: true
    attribute :tilt, :integer, public?: true
    attribute :zoom, :integer, public?: true
    attribute :preset_id, :string, public?: true
    attribute :preset_name, :string, public?: true
    attribute :reason, :string, public?: true

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :camera_source, Source do
      public? true
      define_attribute? false
      source_attribute :camera_source_id
    end
  end

  @doc "Appends one row as the system."
  @spec record(map()) :: {:ok, t()} | {:error, term()}
  def record(attrs) do
    __MODULE__
    |> Ash.Changeset.for_create(:record, attrs, actor: SystemActor.system(:camera_ptz_audit))
    |> Ash.create()
  end
end
