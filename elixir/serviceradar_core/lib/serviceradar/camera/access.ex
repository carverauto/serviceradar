defmodule ServiceRadar.Camera.Access do
  @moduledoc """
  The one rule for who may see a camera.

  A user may use a camera under a permission key when they hold the key
  fleet-wide, or when any membership of the camera's device is in a device group
  they hold a grant for under that key, or in a descendant of one. Live video,
  camera inventory and counts use `view_permission/0`; recordings, thumbnails,
  timelines, clips and semantic search use `recordings_permission/0`.

  `scope/2` states the rule once. Ash reads apply it through
  `ServiceRadar.Policies.Checks.CameraAccess`, SRQL applies the same scope inside
  the compiled `in:cameras` query, and code that reads camera data as the system
  asks `allowed?/3` about the camera first.

  Granted group ids are resolved from the user's cached authorization context,
  which a grant, group or profile change invalidates, and device membership is
  read by the query itself. Revoking a grant or moving a device out of the group
  therefore applies to the next check.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  require Ash.Query

  @view_permission "devices.cameras.view"
  @recordings_permission "devices.cameras.recordings.view"

  # Administering recording covers every camera's recordings by definition, so
  # these keys are fleet-wide only and cannot be granted on a device group.
  @recording_settings_permissions [
    "settings.recording.view",
    "settings.recording.manage",
    "settings.recording.operate"
  ]

  @typedoc "Every camera, or the cameras whose device is in one of these groups."
  @type scope :: :all | {:device_groups, [String.t()]}

  @doc "The permission that shows a camera and its live video."
  @spec view_permission() :: String.t()
  def view_permission, do: @view_permission

  @doc "The permission that shows a camera's recordings."
  @spec recordings_permission() :: String.t()
  def recordings_permission, do: @recordings_permission

  @doc """
  Which cameras `actor` may use under `permission`. `{:device_groups, []}` is no
  camera at all; the group ids already include every descendant group.
  """
  @spec scope(term(), String.t()) :: scope()
  def scope(actor, permission) when is_binary(permission) do
    if SystemActor.system_actor?(actor) or fleet_wide?(actor, permission) do
      :all
    else
      {:device_groups, RBAC.granted_device_group_ids(actor, permission)}
    end
  end

  @doc """
  Whether `actor` may use at least one group of cameras under `permission`: the
  check for opening a camera page, never for a particular camera.
  """
  @spec any?(term(), String.t()) :: boolean()
  def any?(actor, permission), do: scope(actor, permission) != {:device_groups, []}

  @doc """
  Whether `actor` may use the camera `camera_source_id` under `permission`.
  A camera that does not exist is not allowed to a scoped actor, exactly like one
  outside their grants.
  """
  @spec allowed?(term(), String.t(), String.t()) :: boolean()
  def allowed?(actor, permission, camera_source_id) do
    case scope(actor, permission) do
      :all -> true
      {:device_groups, []} -> false
      {:device_groups, ids} -> in_groups?(camera_source_id, ids)
    end
  end

  @doc """
  Whether `actor` may read the recordings of `camera_source_id`: through
  `recordings_permission/0`, or by administering recording.
  """
  @spec recordings_allowed?(term(), String.t()) :: boolean()
  def recordings_allowed?(actor, camera_source_id) do
    Enum.any?(@recording_settings_permissions, &fleet_wide?(actor, &1)) or
      allowed?(actor, @recordings_permission, camera_source_id)
  end

  defp fleet_wide?(actor, permission),
    do: ActorHasPermission.match?(actor, [permission: permission], %{})

  defp in_groups?(camera_source_id, ids) do
    Source
    |> Ash.Query.for_read(:read, %{}, actor: SystemActor.system(:camera_access))
    |> Ash.Query.filter(
      id == ^camera_source_id and
        exists(device_group_memberships, device_group_id in ^ids)
    )
    |> Ash.exists()
    |> case do
      {:ok, found?} -> found?
      {:error, _reason} -> false
    end
  end
end
