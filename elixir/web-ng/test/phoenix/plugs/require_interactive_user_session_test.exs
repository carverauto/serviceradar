defmodule ServiceRadarWebNGWeb.Plugs.RequireInteractiveUserSessionTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Plugs.RequireInteractiveUserSession

  @moduletag :db_free

  test "allows an active interactive user with no API token or API key assigns" do
    conn =
      "GET"
      |> Plug.Test.conn("/api/v1/user/preferences")
      |> assign(:current_scope, Scope.for_user(active_user()))
      |> RequireInteractiveUserSession.call([])

    refute conn.halted
  end

  test "rejects typ: api OAuth/CLI/mobile bearer tokens with 403 even when user is active" do
    for assigns <- [
          %{oauth_token_scope: ""},
          %{oauth_token_scope: "read"},
          %{oauth_token_scope: "admin"},
          %{oauth_token_scope: "mobile"},
          %{oauth_grant_id: Ecto.UUID.generate()},
          %{oauth_client_id: Ecto.UUID.generate()}
        ] do
      conn =
        "GET"
        |> Plug.Test.conn("/api/v1/user/preferences")
        |> assign(:current_scope, Scope.for_user(active_user()))
        |> Map.update!(:assigns, &Map.merge(&1, assigns))
        |> RequireInteractiveUserSession.call([])

      assert conn.halted
      assert conn.status == 403
      assert Jason.decode!(conn.resp_body)["error"] == "forbidden"
    end
  end

  test "rejects static API keys and Ash API tokens with 403" do
    for conn <- [
          "GET"
          |> Plug.Test.conn("/api/v1/user/preferences")
          |> assign(:current_scope, %Scope{user: nil})
          |> assign(:api_key_auth, true),
          "GET"
          |> Plug.Test.conn("/api/v1/user/preferences")
          |> assign(:current_scope, Scope.for_user(active_user()))
          |> assign(:api_token_scope, :admin),
          "GET"
          |> Plug.Test.conn("/api/v1/user/preferences")
          |> assign(:current_scope, Scope.for_user(active_user()))
          |> put_req_header("x-api-key", "sr_synthetic_key")
        ] do
      result = RequireInteractiveUserSession.call(conn, [])

      assert result.halted
      assert result.status == 403
      assert Jason.decode!(result.resp_body)["error"] == "forbidden"
    end
  end

  test "rejects missing or inactive user with 401" do
    for scope <- [
          nil,
          Scope.for_user(nil),
          Scope.for_user(%User{id: Ecto.UUID.generate(), email: "inactive@example.com", status: :inactive})
        ] do
      conn =
        "GET"
        |> Plug.Test.conn("/api/v1/user/preferences")
        |> assign(:current_scope, scope)
        |> RequireInteractiveUserSession.call([])

      assert conn.halted
      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["error"] == "authentication_required"
    end
  end

  defp active_user do
    %User{
      id: Ecto.UUID.generate(),
      email: "interactive@example.com",
      role: :viewer,
      status: :active
    }
  end
end
