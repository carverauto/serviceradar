defmodule ServiceRadarWebNGWeb.Api.MobileJSON do
  @moduledoc """
  The JSON the iOS and Android apps decode.

  `//contracts/mobile` holds rendered copies that both apps test against. Apps in
  the stores are older than the server they talk to, so adding a field is safe,
  but renaming or removing one breaks them.
  """

  use ServiceRadarWebNGWeb, :verified_routes

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.OAuth.Client

  # The apps compare this with the range they support. Raise it only when an
  # older app can no longer work with this server.
  @api_level 1

  @doc """
  The discovery document. `unavailable_reason` is nil when the app can sign in.

  Paths have no scheme or host. The app adds them to the address the user
  entered, so a proxy that hides the public address cannot send it elsewhere.
  """
  @spec discovery(String.t() | nil) :: map()
  def discovery(unavailable_reason) do
    {:ok, %Client{redirect: {:exact, redirect_uri}} = client} = Client.fetch("serviceradar-mobile")

    %{
      product: "serviceradar",
      api_level: @api_level,
      sign_in: %{available: is_nil(unavailable_reason), reason: unavailable_reason},
      oauth: %{
        client_id: client.id,
        scope: Enum.join(client.scopes, " "),
        redirect_uri: redirect_uri,
        authorization_path: ~p"/oauth/authorize",
        token_path: ~p"/oauth/token",
        revocation_path: ~p"/oauth/revoke"
      }
    }
  end

  @spec bootstrap(%{
          user: map(),
          permissions: Enumerable.t(),
          features: [map()],
          home_dashboard: Homepage.dashboard() | nil
        }) :: map()
  def bootstrap(%{user: user, permissions: permissions, features: features, home_dashboard: home_dashboard}) do
    %{
      api_level: @api_level,
      user: %{
        id: user.id,
        email: to_string(user.email),
        display_name: user.display_name,
        role: user.role,
        timezone: user.timezone
      },
      permissions: Enum.sort(permissions),
      features: Enum.map(features, &Map.take(&1, [:id, :available, :reason])),
      home_dashboard: home_dashboard && dashboard(home_dashboard)
    }
  end

  defp dashboard({:authored, dashboard} = target) do
    %{
      type: "authored",
      id: dashboard.id,
      title: dashboard.title,
      native: false,
      path: Homepage.dashboard_path(target)
    }
  end

  # A package dashboard is addressed by its route slug everywhere in the web.
  defp dashboard({:package, instance} = target) do
    %{
      type: "package",
      id: instance.route_slug,
      title: instance.name,
      native: not is_nil(Dashboards.mobile_view(instance.dashboard_package)),
      path: Homepage.dashboard_path(target)
    }
  end
end
