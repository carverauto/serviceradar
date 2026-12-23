defmodule ServiceRadarWebNGWeb.CameraAccess do
  @moduledoc """
  `ServiceRadar.Camera.Access` for a web scope.

  Every camera surface asks here instead of testing a camera permission, because
  a permission test alone refuses a user whose access comes from a device group
  grant. The one-argument checks decide whether a page, action or API is
  available to the caller at all. Which cameras they get is decided per camera:
  by the Ash policies when the camera is read as the caller, or by
  `can_view?/2`.
  """

  alias ServiceRadar.Camera.Access
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC

  @doc "Whether the caller may view any camera."
  @spec can_view?(term()) :: boolean()
  def can_view?(scope), do: Access.any?(actor(scope), Access.view_permission())

  @doc "Whether the caller may view this camera and its live video."
  @spec can_view?(term(), String.t()) :: boolean()
  def can_view?(scope, camera_source_id), do: Access.allowed?(actor(scope), Access.view_permission(), camera_source_id)

  @doc "The cameras the caller may view, for a query Ash does not build."
  @spec view_scope(term()) :: Access.scope()
  def view_scope(scope), do: Access.scope(actor(scope), Access.view_permission())

  @doc "Whether the caller may view any camera's recordings."
  @spec can_view_recordings?(term()) :: boolean()
  def can_view_recordings?(scope), do: Access.any?(actor(scope), Access.recordings_permission())

  @doc """
  Whether the caller may view this camera's recorded footage: archive, playback,
  thumbnails. Only the recordings permission, fleet-wide or by group, gives it;
  administering recording does not.
  """
  @spec can_view_recordings?(term(), String.t()) :: boolean()
  def can_view_recordings?(scope, camera_source_id),
    do: Access.allowed?(actor(scope), Access.recordings_permission(), camera_source_id)

  @doc """
  Which of these cameras the caller may still view, in one query; `{:error, _}`
  when the check could not run, so a page keeps what it shows until the next one.
  """
  @spec fetch_viewable_ids(term(), [String.t()]) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def fetch_viewable_ids(scope, camera_source_ids),
    do: Access.fetch_allowed_ids(actor(scope), Access.view_permission(), camera_source_ids)

  @doc "`recording_camera_ids/2`, with `{:error, _}` when the check could not run."
  @spec fetch_recording_ids(term(), [String.t()]) :: {:ok, MapSet.t(String.t())} | {:error, term()}
  def fetch_recording_ids(scope, camera_source_ids),
    do: Access.fetch_allowed_ids(actor(scope), Access.recordings_permission(), camera_source_ids)

  @doc """
  Whether the caller may move this camera, which needs its live view too;
  `{:error, _}` when the check could not run.
  """
  @spec fetch_can_move(term(), String.t()) :: {:ok, boolean()} | {:error, term()}
  def fetch_can_move(scope, camera_source_id) do
    with {:ok, viewable} <- fetch_viewable_ids(scope, [camera_source_id]),
         {:ok, movable} <- Access.fetch_allowed_ids(actor(scope), Access.ptz_permission(), [camera_source_id]) do
      {:ok, camera_source_id in viewable and camera_source_id in movable}
    end
  end

  @doc "Which of these cameras' recordings the caller may view, in one query."
  @spec recording_camera_ids(term(), [String.t()]) :: MapSet.t(String.t())
  def recording_camera_ids(scope, camera_source_ids),
    do: Access.allowed_ids(actor(scope), Access.recordings_permission(), camera_source_ids)

  @doc "`can_view?/1` for `with` chains."
  @spec authorize_view(term()) :: :ok | {:error, :forbidden}
  def authorize_view(scope), do: if(can_view?(scope), do: :ok, else: {:error, :forbidden})

  @doc """
  Rebuilds the caller's current authority from persistence and requires that it
  may view some camera's recordings. Read the camera with the returned scope.
  """
  @spec authorize_recordings(term()) :: {:ok, Scope.t()} | {:error, :permission_revoked}
  def authorize_recordings(scope) do
    with {:ok, current} <- RBAC.authorize_current(scope, []) do
      if can_view_recordings?(current), do: {:ok, current}, else: {:error, :permission_revoked}
    end
  end

  defp actor(%Scope{} = scope) do
    {:ok, actor} = Ash.Scope.ToOpts.get_actor(scope)
    actor
  end

  defp actor(_scope), do: nil
end
