defmodule ServiceRadarWebNGWeb.Api.UserSessionAuthTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  @moduletag :db_free

  setup do
    %{user: %{id: Ecto.UUID.generate(), email: "sudo-user@example.com"}}
  end

  test "cast_uuid accepts only the textual RFC 4122 form" do
    assert {:ok, "123e4567-e89b-12d3-a456-426614174000"} =
             UserSessionAuth.cast_uuid("123E4567-E89B-12D3-A456-426614174000")

    for value <- ["abcdefghijklmnop", "123e4567e89b12d3a456426614174000", "", "not-a-uuid", nil, ["x"]] do
      assert {:error, :invalid_uuid} = UserSessionAuth.cast_uuid(value)
    end
  end

  test "a fresh reauthentication in the user's own session satisfies sudo", %{user: user} do
    conn = conn_for(user, %{"user_token" => token_for(user.id), "sudo_authenticated_at" => now()})

    assert UserSessionAuth.sudo_authenticated?(conn)
  end

  test "another user's recently reauthenticated session does not grant sudo", %{user: user} do
    other_id = Ecto.UUID.generate()
    conn = conn_for(user, %{"user_token" => token_for(other_id), "sudo_authenticated_at" => now()})

    refute UserSessionAuth.sudo_authenticated?(conn)
  end

  test "a request without a session token does not grant sudo", %{user: user} do
    conn = conn_for(user, %{"sudo_authenticated_at" => now()})

    refute UserSessionAuth.sudo_authenticated?(conn)
  end

  test "a reauthentication older than the sudo window does not grant sudo", %{user: user} do
    stale = now() - 21 * 60
    conn = conn_for(user, %{"user_token" => token_for(user.id), "sudo_authenticated_at" => stale})

    refute UserSessionAuth.sudo_authenticated?(conn)
  end

  defp conn_for(user, session) do
    "PUT"
    |> Plug.Test.conn("/api/v1/user/password")
    |> Plug.Test.init_test_session(session)
    |> assign(:current_scope, Scope.for_user(user))
  end

  defp token_for(user_id) do
    jwk = JOSE.JWK.from_oct("user-session-auth-test-secret")

    jwk
    |> JOSE.JWT.sign(%{"alg" => "HS256"}, %{"sub" => "user:#{user_id}", "typ" => "access"})
    |> JOSE.JWS.compact()
    |> elem(1)
  end

  defp now, do: System.system_time(:second)
end
