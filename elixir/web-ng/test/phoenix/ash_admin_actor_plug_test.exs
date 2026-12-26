defmodule ServiceRadarWebNGWeb.AshAdminActorPlugTest do
  @moduledoc """
  Calls `AshAdmin.ActorPlug`, not our module, so these tests also fail when
  AshAdmin was compiled without the `:actor_plug` setting.
  """

  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope

  @moduletag :db_free

  @client_settings %{
    "actor_authorizing" => "false",
    "actor_domain" => "Identity",
    "actor_paused" => "true",
    "actor_resource" => "User",
    "tenant" => "other"
  }

  test "the signed-in user is the actor and client settings are ignored" do
    user = %{id: Ecto.UUID.generate(), email: "dev-tools@example.com", role: :admin}
    scope = Scope.for_user(user, permissions: MapSet.new(["settings.rbac.manage"]))

    assigns = actor_assigns(scope)

    assert assigns[:actor].id == user.id
    assert assigns[:actor].permissions == scope.permissions
    assert assigns[:authorizing] == true
    assert assigns[:actor_paused] == false
    assert assigns[:actor_controls?] == false
    assert assigns[:tenant_controls?] == false
    assert assigns[:tenant] == nil
  end

  test "authorization stays on without a signed-in user" do
    assigns = actor_assigns(Scope.for_user(nil))

    assert assigns[:actor] == nil
    assert assigns[:authorizing] == true
  end

  test "request cookies do not change the connection" do
    conn =
      :get
      |> Plug.Test.conn("/dev/ash")
      |> Plug.Test.put_req_cookie("tenant", "other")
      |> Plug.Test.put_req_cookie("actor_authorizing", "false")
      |> Plug.Conn.fetch_cookies()

    assert AshAdmin.ActorPlug.set_actor_session(conn) == conn
  end

  defp actor_assigns(scope) do
    socket = %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      transport_pid: self(),
      assigns: %{__changed__: %{}, flash: %{}, current_scope: scope},
      private: %{connect_params: @client_settings, live_temp: %{}}
    }

    AshAdmin.ActorPlug.actor_assigns(socket, @client_settings)
  end
end
