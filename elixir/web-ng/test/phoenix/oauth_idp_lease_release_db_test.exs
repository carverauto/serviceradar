defmodule ServiceRadarWebNGWeb.OAuthIdpLeaseReleaseDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous_checker = Application.get_env(:serviceradar_web_ng, :mcp_idp_session_checker)

    on_exit(fn ->
      if previous_checker,
        do: Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, previous_checker),
        else: Application.delete_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    end)

    %{user: viewer_user_fixture()}
  end

  # A check that crashes while it holds the lease must give it back: otherwise
  # every refresh waits out the lease and fails until it expires.
  test "a check that crashes gives its lease back and keeps the sign-in", %{user: user} do
    Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> raise "synthetic crash" end)

    {grant, tokens} = sign_in(user, installation(), sso())

    assert_raise RuntimeError, "synthetic crash", fn -> refresh(tokens.refresh_token) end
    refute reload(grant).revoked_at
    refute reload(grant).idp_check_until

    Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> {:ok, "synthetic-next"} end)

    assert {:ok, %{refresh_token: _}} = refresh(tokens.refresh_token)
  end

  defp sso,
    do: %{
      auth_method: :oidc,
      idp_iss: "https://idp.example.com",
      idp_sid: "sid-crash",
      idp_refresh_token: "synthetic-first"
    }
end
