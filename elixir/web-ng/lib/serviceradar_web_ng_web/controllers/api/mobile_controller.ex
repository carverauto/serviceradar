defmodule ServiceRadarWebNGWeb.Api.MobileController do
  @moduledoc """
  What the iOS and Android apps ask first: whether they can sign in here, and
  what the signed-in user can use.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.MobileErrors
  alias ServiceRadarWebNGWeb.Api.MobileJSON
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.MobileFeatures
  alias ServiceRadarWebNGWeb.MobileSetup

  @doc """
  GET /.well-known/serviceradar/mobile

  Public. It must never say more than the app needs to start sign-in: no
  software version, no users and no inventory.
  """
  def discovery(conn, _params) do
    case MobileSetup.available() do
      # Behind an authenticating gateway the browser gets through, but the app's
      # API calls do not.
      {:error, :passive_proxy} -> json(conn, MobileJSON.discovery("passive_proxy"))
      :ok -> json(conn, MobileJSON.discovery(nil))
      {:error, _reason} -> MobileErrors.unavailable(conn)
    end
  end

  @doc "GET /api/mobile/v1/bootstrap"
  def bootstrap(conn, _params) do
    scope = conn.assigns.current_scope

    json(
      conn,
      MobileJSON.bootstrap(%{
        user: scope.user,
        permissions: permissions(scope),
        features: MobileFeatures.list(scope, access(scope)),
        home_dashboard: Homepage.resolve(scope).dashboard
      })
    )
  end

  defp access(scope) do
    %{
      package_dashboard?: fn -> Dashboards.any_viewable_instance?(scope: scope) end,
      view_cameras?: CameraAccess.can_view?(scope),
      view_recordings?: CameraAccess.can_view_recordings?(scope)
    }
  end

  # A role profile may store an old alias of a key. The apps know only the
  # current names.
  defp permissions(scope) do
    scope
    |> RBAC.permissions_for_scope()
    |> MapSet.new(&Catalog.canonical_key/1)
  end
end
