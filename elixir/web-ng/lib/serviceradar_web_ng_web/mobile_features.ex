defmodule ServiceRadarWebNGWeb.MobileFeatures do
  @moduledoc """
  The areas of the mobile apps, and whether a user can use each one here.

  An unavailable feature has one reason code:

    * `permission_required` -- the user lacks the permission. The apps hide it.
    * `starrocks_required`, `webrtc_disabled` -- the user may use it, but this
      installation does not provide it. The apps say why.

  The permission is checked first, as SRQL does, so an installation reason always
  means that the user is allowed. The reasons only steer the apps' screens: each
  endpoint still checks the user itself.
  """

  alias ServiceRadar.Analytics.StarRocks.Readers
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.CameraRelayWebRTC
  alias ServiceRadarWebNG.RBAC

  @type feature :: %{id: String.t(), available: boolean(), reason: String.t() | nil}

  @observability_permissions ~w(
    observability.logs.view
    observability.metrics.view
    observability.traces.view
    observability.events.view
    observability.alerts.view
  )

  @camera_permissions ~w(devices.cameras.view devices.cameras.recordings.view)

  @spec list(Scope.t()) :: [feature()]
  def list(scope) do
    devices? = RBAC.can?(scope, "devices.view")

    [
      feature("dashboards", RBAC.can?(scope, "analytics.view")),
      feature("devices", devices?),
      feature("observability", RBAC.can_any?(scope, @observability_permissions)),
      feature("flows", RBAC.can?(scope, "observability.netflow.view"), flows_unavailable()),
      feature("cameras", devices? and RBAC.can_any?(scope, @camera_permissions)),
      # Separate from `cameras`: without WebRTC the apps still show stills and recordings.
      feature("camera_live_view", devices? and RBAC.can?(scope, "devices.cameras.view"), live_view_unavailable())
    ]
  end

  defp feature(id, permitted?, unavailable_reason \\ nil) do
    reason = if permitted?, do: unavailable_reason, else: "permission_required"

    %{id: id, available: is_nil(reason), reason: reason}
  end

  defp flows_unavailable do
    case Readers.backend(:flows) do
      {:error, reason} -> Atom.to_string(reason)
      _backend -> nil
    end
  end

  # The other live transport needs the web's session cookie, so the apps have only WebRTC.
  defp live_view_unavailable do
    if !CameraRelayWebRTC.enabled?(), do: "webrtc_disabled"
  end
end
