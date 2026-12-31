defmodule ServiceRadarWebNG.OAuth.SignInRuleTest do
  # async: false -- the break-glass switch is application configuration.
  use ExUnit.Case, async: false

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.OAuth.SignInRule

  @moduletag :db_free

  @sso {:ok, %{is_enabled: true, mode: :active_sso}}
  @proxy {:ok, %{is_enabled: true, mode: :passive_proxy}}
  @password_only {:ok, %{is_enabled: true, mode: :password_only}}
  @unreadable {:error, :load_failed}

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :auth, [])
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :auth, previous) end)
    break_glass(false)
  end

  test "a password grant goes on only while its account may sign in with a password" do
    for settings <- [@sso, @proxy, {:error, :not_configured}] do
      assert SignInRule.grant(password_grant(), user(), settings) == :deny
      assert SignInRule.grant(password_grant(), user(local_login_enabled: true), settings) == :allow
    end

    assert SignInRule.grant(password_grant(), user(), @password_only) == :allow
  end

  test "a password grant under break glass lasts as long as the switch is on" do
    break_glass(true)
    assert SignInRule.grant(password_grant(), user(), @sso) == :allow

    break_glass(false)
    assert SignInRule.grant(password_grant(), user(), @sso) == :deny
  end

  test "settings that cannot be read decide nothing for an account that needs them" do
    assert SignInRule.grant(password_grant(), user(), @unreadable) == :undecided
    assert SignInRule.grant(password_grant(), user(local_login_enabled: true), @unreadable) == :allow
  end

  test "single sign-on and gateway grants never ask" do
    for method <- [:oidc, :gateway], settings <- [@sso, @proxy, @unreadable] do
      assert SignInRule.grant(%McpOAuthGrant{auth_method: method}, user(), settings) == :allow
    end
  end

  test "a grant stored as a password sign-in never asks for an account without a password" do
    assert SignInRule.grant(password_grant(), user(hashed_password: nil), @proxy) == :allow
  end

  test "a password grant asks whatever else is stored about it or its account" do
    opened_at = ~U[2027-01-15 08:00:00Z]

    for {grant, user} <- [
          # An SSO grant that a password sign-in took over kept its provider.
          {%{password_grant() | idp_iss: "https://idp.example.com", idp_sid: "sid-1"}, user()},
          # The method of a removed provider is cleared on the account.
          {password_grant(), user(last_auth_method: nil)},
          # The limit on sessions may have been longer when the grant was opened.
          {%{password_grant() | inserted_at: opened_at}, user(last_login_at: DateTime.shift(opened_at, day: -400))}
        ] do
      assert SignInRule.grant(grant, user, @proxy) == :deny
    end
  end

  test "a password session may authorize only while its account may sign in with a password" do
    password = %{auth_method: :password, idp_iss: nil, idp_sid: nil}

    assert SignInRule.session(password, user(), @sso) == :deny
    assert SignInRule.session(password, user(last_auth_method: nil), @sso) == :deny
    assert SignInRule.session(password, user(), @unreadable) == :undecided
    assert SignInRule.session(password, user(local_login_enabled: true), @sso) == :allow

    for method <- [:oidc, :gateway], do: assert(SignInRule.session(%{auth_method: method}, user(), @sso) == :allow)
  end

  test "passkey claims retain their method without changing an unmarked password login" do
    assert IdP.auth_method(%{"service_radar_auth_method" => "passkey"}) == :passkey
    assert IdP.auth_method(%{service_radar_auth_method: :passkey}) == :passkey
    assert IdP.auth_method(%{}) == :password
    assert IdP.auth_method(%{"unrelated" => true}) == :gateway
    assert IdP.auth_method(%{"service_radar_auth_method" => "other"}) == nil
  end

  test "approval and token issue recheck passkey policy independently of emergency passwords" do
    ServiceRadarWebNGWeb.SignInPolicyHelpers.configure_passkey_origin()
    session = %{auth_method: :passkey}
    grant = %McpOAuthGrant{auth_method: :passkey}
    enabled = {:ok, %{is_enabled: false, mode: :password_only, passkeys_enabled: true}}
    restricted = {:ok, %{is_enabled: true, mode: :active_sso, passkeys_enabled: true}}
    local = user(status: :active)

    for emergency? <- [false, true] do
      break_glass(emergency?)

      for {account, settings, decision} <- [
            {local, enabled, :allow},
            {local, @password_only, :deny},
            {local, restricted, :deny},
            {%{local | local_login_enabled: true}, restricted, :allow},
            {%{local | hashed_password: nil}, enabled, :deny},
            {%{local | external_id: "external-example"}, enabled, :deny},
            {%{local | status: :inactive}, enabled, :deny},
            {local, @unreadable, :undecided}
          ] do
        assert SignInRule.session(session, account, settings) == decision
        assert SignInRule.grant(grant, account, settings) == decision
      end
    end
  end

  defp password_grant, do: %McpOAuthGrant{auth_method: :password}

  defp user(attrs \\ []) do
    struct!(
      User,
      Keyword.merge([hashed_password: "hash", local_login_enabled: false, last_auth_method: :password], attrs)
    )
  end

  defp break_glass(on?), do: Application.put_env(:serviceradar_web_ng, :auth, force_local_login: on?, disable_sso: false)
end
