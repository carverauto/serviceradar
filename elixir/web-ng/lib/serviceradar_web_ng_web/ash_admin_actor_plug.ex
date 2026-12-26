defmodule ServiceRadarWebNGWeb.AshAdminActorPlug do
  @moduledoc """
  Makes AshAdmin act as the signed-in user, with authorization always on.

  The actor comes from the `current_scope` that
  `ServiceRadarWebNGWeb.UserAuth.on_mount/4` assigned to the socket. Cookies,
  connect params and the AshAdmin session keys are never read, and the controls
  that would change the actor, the tenant or authorization are off.
  """

  @behaviour AshAdmin.ActorPlug

  @impl true
  def actor_assigns(socket, _session) do
    [
      actor: actor(socket.assigns[:current_scope]),
      actor_controls?: false,
      actor_paused: false,
      authorizing: true,
      tenant: nil,
      tenant_controls?: false
    ]
  end

  @impl true
  def set_actor_session(conn), do: conn

  defp actor(nil), do: nil

  defp actor(scope) do
    {:ok, actor} = Ash.Scope.ToOpts.get_actor(scope)
    actor
  end
end
