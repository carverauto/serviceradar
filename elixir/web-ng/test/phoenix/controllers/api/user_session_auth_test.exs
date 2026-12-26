defmodule ServiceRadarWebNGWeb.Api.UserSessionAuthTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  @moduletag :db_free

  test "idp_from_conn preserves bearer sign_in auth_method even when empty session was initialized" do
    issued_at = System.system_time(:second)

    conn =
      "GET"
      |> Plug.Test.conn("/api/v1/user/api-credentials")
      |> Plug.Test.init_test_session(%{})
      |> assign(:sign_in, %{auth_method: :oidc, issued_at: issued_at})

    idp = UserSessionAuth.idp_from_conn(conn)

    assert idp.auth_method == :oidc
    assert idp.session_issued_at == issued_at
  end

  test "idp_from_conn reads IdP session metadata when user_token is present in session" do
    scope =
      Scope.for_user(%{id: Ecto.UUID.generate(), email: "oidc-user@example.com"},
        identity_claims: %{
          "service_radar_auth_method" => "oidc",
          "iss" => "https://idp.example.com",
          "sid" => "sid-123"
        }
      )

    conn =
      "GET"
      |> Plug.Test.conn("/api/v1/user/api-credentials")
      |> Plug.Test.init_test_session(%{"user_token" => "session-token"})
      |> assign(:current_scope, scope)

    idp = UserSessionAuth.idp_from_conn(conn)

    assert idp.auth_method == :oidc
    assert idp.idp_iss == "https://idp.example.com"
    assert idp.idp_sid == "sid-123"
  end
end
