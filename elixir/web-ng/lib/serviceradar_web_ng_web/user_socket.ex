defmodule ServiceRadarWebNGWeb.UserSocket do
  use Phoenix.Socket

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.UserAuth

  channel("dashboards:*", ServiceRadarWebNGWeb.DashboardFrameChannel)
  channel("notifications:*", ServiceRadarWebNGWeb.NotificationFirehoseChannel)
  channel("topology:tiles", ServiceRadarWebNGWeb.TopologyTileChannel)

  @impl true
  def connect(_params, socket, connect_info) do
    with %{session: %{"user_token" => token} = session} <- connect_info,
         {:ok, user, _claims} <- Guardian.verify_token(token),
         true <- UserAuth.session_permitted?(session["identity_claims"], user) do
      scope = Scope.for_user(user, permissions: RBAC.permissions_for_user(user))

      {:ok,
       socket
       |> assign(:current_user, user)
       |> assign(:current_scope, scope)}
    else
      _ -> :error
    end
  end

  @impl true
  def id(socket), do: "users_sessions:#{socket.assigns.current_user.id}"
end
