defmodule ServiceRadarWebNGWeb.OAuthRefreshExpiryDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query, only: [from: 2]
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadarWebNG.OAuth

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_idp_session_checker)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, previous),
        else: Application.delete_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    end)

    %{user: viewer_user_fixture()}
  end

  # An expired token is refused on its own. Asking the identity provider first
  # would let its refusal end a sign-in other tokens still use.
  test "an expired refresh token is refused without asking the identity provider", %{user: user} do
    refuse_every_session()
    {grant, tokens} = sign_in(user, installation(), idp())
    expire(tokens.refresh_token)

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    refute_received :idp_asked
    refute reload(grant).revoked_at
  end

  test "so is one that expired because an administrator shortened the limit", %{user: user} do
    refuse_every_session()
    {grant, tokens} = sign_in(user, installation(), idp())
    age_sign_in(grant, 72)
    set_limits(%{mobile_idle_days: 2})

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    refute_received :idp_asked
    refute reload(grant).revoked_at
  end

  defp refuse_every_session do
    test_pid = self()

    Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _grant ->
      send(test_pid, :idp_asked)
      false
    end)
  end

  defp idp, do: sso(idp_sid: "sid-expiry", idp_refresh_token: "synthetic-expiry-token")

  defp expire(plaintext) do
    hash = OAuth.sha256_hex(plaintext)
    past = DateTime.shift(DateTime.utc_now(), minute: -1)

    ServiceRadar.Repo.update_all(
      from(t in {"mcp_oauth_refresh_tokens", ServiceRadar.Identity.McpOAuthRefreshToken},
        where: t.token_hash == ^hash,
        update: [set: [expires_at: ^past]]
      ),
      []
    )
  end
end
