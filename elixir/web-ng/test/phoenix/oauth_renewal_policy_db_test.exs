defmodule ServiceRadarWebNGWeb.OAuthRenewalPolicyDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @mcp_redirect "http://127.0.0.1:43721/callback"

  setup do
    restore_sign_in_policy_on_exit()
    put_auth_mode(:active_sso)
    %{user: record_password_sign_in(viewer_user_fixture())}
  end

  test "a password sign-in ends at the next refresh once its account needs SSO", %{user: user} do
    {grant, tokens} = sign_in(user, installation())
    assert {:ok, tokens} = refresh(tokens.refresh_token)

    user = put_local_login(user, false)

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
    assert Guardian.verify_token(tokens.access_token, token_type: "api") == {:error, :grant_revoked}
    assert [%{"error" => "local_login_denied"}] = revocations(grant)

    # The end is final: permission given back later revives nothing.
    put_local_login(user, true)
    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
  end

  test "a password sign-in ends once the installation requires SSO", %{user: user} do
    user = put_local_login(user, false)
    put_auth_mode(:password_only)
    {grant, tokens} = sign_in(user, installation())

    put_auth_mode(:active_sso)

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "a grant made under break glass is refreshed only while the switch is on", %{user: user} do
    user = put_local_login(user, false)
    put_break_glass(true)
    {grant, tokens} = sign_in(user, installation())
    assert {:ok, tokens} = refresh(tokens.refresh_token)

    put_break_glass(false)

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "settings that cannot be read issue nothing and end nothing", %{user: user} do
    user = put_local_login(user, false)
    put_auth_mode(:password_only)
    {grant, tokens} = sign_in(user, installation())

    put_auth_mode({:error, :unavailable})
    assert refresh(tokens.refresh_token) == {:error, :temporarily_unavailable}
    refute reload(grant).revoked_at

    put_auth_mode(:password_only)
    assert {:ok, _tokens} = refresh(tokens.refresh_token)
  end

  test "switching to a passkey replaces just the previous installation grant", %{user: user} do
    configure_passkey_origin()
    put_passkey_policy(true)
    phone = installation()
    {original, previous} = sign_in(user, phone)
    {other, other_tokens} = sign_in(user, installation())

    {replacement, tokens} = sign_in(user, installation(id: phone.id), %{auth_method: :passkey})

    assert reload(original).revoked_at
    assert refresh(previous.refresh_token) == {:error, :invalid_grant}
    refute reload(other).revoked_at
    assert {:ok, _} = refresh(other_tokens.refresh_token)
    assert replacement.auth_method == :passkey
    assert {replacement.idp_sid, replacement.idp_iss, replacement.idp_refresh_token} == {nil, nil, nil}
    assert {:ok, _} = refresh(tokens.refresh_token)
  end

  test "a passkey approval cannot be exchanged after policy is disabled", %{user: user} do
    configure_passkey_origin()
    put_passkey_policy(true)
    phone = installation()
    {:ok, grant, url} = Server.complete_authorization(user, phone.params, %{auth_method: :passkey})
    assert grant.auth_method == :passkey

    put_passkey_policy(false)
    put_cached_passkey_policy(true)
    put_break_glass(true)
    assert Server.exchange_code(code_params(code(url), phone)) == {:error, :invalid_grant}
    assert reload(grant).revoked_at

    assert Server.complete_authorization(user, installation().params, %{auth_method: :passkey}) ==
             {:error, :local_login_denied}
  end

  test "passkey renewal requires current policy and keeps the grant on a settings failure", %{user: user} do
    configure_passkey_origin()
    put_passkey_policy(true)
    {grant, tokens} = sign_in(user, installation(), %{auth_method: :passkey})

    assert {:error, :temporarily_unavailable} =
             with_unreadable_settings(fn -> refresh(tokens.refresh_token) end)

    refute reload(grant).revoked_at

    assert {:ok, rotated} = refresh(tokens.refresh_token)
    put_passkey_policy(false)
    put_cached_passkey_policy(true)
    assert refresh(rotated.refresh_token) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "a code is exchanged only while its account may use a password", %{user: user} do
    phone = installation()
    {:ok, grant, url} = Server.complete_authorization(user, phone.params, %{auth_method: :password})

    put_local_login(user, false)

    assert Server.exchange_code(code_params(code(url), phone)) == {:error, :invalid_grant}
    assert reload(grant).revoked_at
  end

  test "a password session of an account that needs SSO authorizes nothing", %{user: user} do
    phone = installation()
    {grant, _tokens} = sign_in(user, phone)
    user = put_local_login(user, false)

    assert Server.complete_authorization(user, installation(id: phone.id).params, %{auth_method: :password}) ==
             {:error, :local_login_denied}

    # The installation's earlier sign-in is not replaced.
    refute reload(grant).revoked_at
  end

  test "an SSO sign-in is refreshed whether or not its account may use a password", %{user: user} do
    {_grant, tokens} = user |> put_local_login(false) |> sign_in(installation(), sso([]))

    assert {:ok, _tokens} = refresh(tokens.refresh_token)
  end

  describe "MCP, whose clients share one grant" do
    setup do
      previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
      on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous) end)
    end

    test "a gateway sign-in is refreshed whether or not its account may use a password" do
      # This person also has a password and has used it before.
      user = admin_user_fixture() |> record_password_sign_in() |> put_local_login(false)

      assert {:ok, tokens} = mcp_sign_in(user, %{auth_method: :gateway})
      assert {:ok, tokens} = Server.refresh(%{"refresh_token" => tokens.refresh_token})
      assert {:ok, _tokens} = Server.refresh(%{"refresh_token" => tokens.refresh_token})
    end

    test "a password sign-in does not go on under a later gateway sign-in" do
      user = record_password_sign_in(admin_user_fixture())
      {:ok, by_password} = mcp_sign_in(user, %{auth_method: :password})
      {:ok, by_gateway} = mcp_sign_in(user, %{auth_method: :gateway})

      assert Server.refresh(%{"refresh_token" => by_password.refresh_token}) == {:error, :invalid_grant}
      assert Guardian.verify_token(by_password.access_token, token_type: "api") == {:error, :grant_revoked}
      assert {:ok, _tokens} = Server.refresh(%{"refresh_token" => by_gateway.refresh_token})
    end

    test "an SSO or gateway sign-in does not go on under a later password sign-in" do
      for idp <- [%{auth_method: :gateway}, sso(idp_sid: "sid-1", idp_refresh_token: "synthetic-token")] do
        user = record_password_sign_in(admin_user_fixture())
        {:ok, earlier} = mcp_sign_in(user, idp)
        {:ok, by_password} = mcp_sign_in(user, %{auth_method: :password})

        assert Server.refresh(%{"refresh_token" => earlier.refresh_token}) == {:error, :invalid_grant}
        assert Guardian.verify_token(earlier.access_token, token_type: "api") == {:error, :grant_revoked}
        assert {:ok, _tokens} = Server.refresh(%{"refresh_token" => by_password.refresh_token})
      end
    end

    test "sign-ins of one kind share the grant" do
      user = record_password_sign_in(admin_user_fixture())

      for idp <- [%{auth_method: :password}, %{auth_method: :gateway}] do
        {:ok, earlier} = mcp_sign_in(user, idp)
        {:ok, _later} = mcp_sign_in(user, idp)

        assert {:ok, _tokens} = Server.refresh(%{"refresh_token" => earlier.refresh_token})
      end
    end

    test "a gateway sign-in stored as a password one goes on under a later gateway sign-in" do
      user = gateway_admin()
      # Only before the update could an account without a password get such a grant.
      put_break_glass(true)
      {:ok, earlier} = mcp_sign_in(user, %{auth_method: :password})
      put_break_glass(false)

      {:ok, _later} = mcp_sign_in(user, %{auth_method: :gateway})

      assert {:ok, _tokens} = Server.refresh(%{"refresh_token" => earlier.refresh_token})
    end

    test "an MCP passkey grant keeps its refresh token when persisted settings fail and stops once disabled" do
      configure_passkey_origin()
      put_passkey_policy(true)
      user = record_password_sign_in(admin_user_fixture())
      {:ok, tokens} = mcp_sign_in(user, %{auth_method: :passkey})

      assert {:error, :temporarily_unavailable} =
               with_unreadable_settings(fn -> Server.refresh(%{"refresh_token" => tokens.refresh_token}) end)

      assert {:ok, rotated} = Server.refresh(%{"refresh_token" => tokens.refresh_token})
      put_passkey_policy(false)
      put_cached_passkey_policy(true)
      assert Server.refresh(%{"refresh_token" => rotated.refresh_token}) == {:error, :invalid_grant}
    end
  end

  # Keep the sandbox's per-query savepoints so a failed settings read does
  # not abort subsequent grant queries or intercept the grant's own rollback.
  defp with_unreadable_settings(fun) do
    ServiceRadar.Repo.query!("SAVEPOINT settings_outage", [], sandbox_subtransaction: false)
    ServiceRadar.Repo.query!("ALTER TABLE platform.auth_settings RENAME TO auth_settings_unreadable")
    fun.()
  after
    ServiceRadar.Repo.query!("ROLLBACK TO SAVEPOINT settings_outage", [], sandbox_subtransaction: false)
  end

  # An account that a gateway provisioned: it has no password.
  defp gateway_admin do
    unique = System.unique_integer([:positive])

    User.provision_sso_user!(
      %{
        email: "gateway-#{unique}@example.com",
        display_name: "Gateway User",
        external_id: "gateway:sub-#{unique}",
        provider: :gateway,
        role: :admin
      },
      actor: system_actor()
    )
  end

  defp mcp_sign_in(user, idp) do
    verifier = OAuth.random_token()

    request = %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => @mcp_redirect,
      "code_challenge" => Pkce.challenge_s256(verifier),
      "scope" => "mcp read",
      "state" => "state-1"
    }

    {:ok, _grant, url} = Server.complete_authorization(user, request, idp)

    Server.exchange_code(%{
      "client_id" => "serviceradar-mcp",
      "code" => code(url),
      "redirect_uri" => @mcp_redirect,
      "code_verifier" => verifier
    })
  end

  defp revocations(grant) do
    Events.flush()

    SecurityEvent
    |> Ash.Query.filter(kind == :oauth_grant_revoked)
    |> Ash.read!(actor: system_actor())
    |> Enum.map(& &1.details)
    |> Enum.filter(&(&1["grant_id"] == grant.id))
  end
end
