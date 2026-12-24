defmodule ServiceRadarWebNG.OAuth.SignInRuleTest do
  # async: false -- the break-glass switch is application configuration.
  use ExUnit.Case, async: false

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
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

  test "a grant stored as a password sign-in that only a gateway can have opened never asks" do
    for {grant, user} <- [
          {%{password_grant() | idp_iss: "https://gateway.example.com"}, user()},
          {%{password_grant() | idp_sid: "sid-1"}, user()},
          {password_grant(), user(hashed_password: nil)},
          {password_grant(), user(last_auth_method: nil)}
        ] do
      assert SignInRule.grant(grant, user, @proxy) == :allow
    end
  end

  test "a grant opened when no password session could still be running never asks" do
    limit = Guardian.session_absolute_timeout_seconds()
    signed_in_at = ~U[2027-01-15 08:00:00Z]
    user = user(last_login_at: signed_in_at)
    opened = fn seconds -> %{password_grant() | inserted_at: DateTime.shift(signed_in_at, second: seconds)} end

    assert SignInRule.grant(opened.(limit + 1), user, @proxy) == :allow
    assert SignInRule.grant(opened.(limit), user, @proxy) == :deny
    # A sign-in after the grant was opened says nothing about the grant.
    assert SignInRule.grant(opened.(-limit - 1), user, @proxy) == :deny
  end

  test "a password session may authorize only while its account may sign in with a password" do
    password = %{auth_method: :password, idp_iss: nil, idp_sid: nil}

    assert SignInRule.session(password, user(), @sso) == :deny
    assert SignInRule.session(password, user(last_auth_method: nil), @sso) == :deny
    assert SignInRule.session(password, user(), @unreadable) == :undecided
    assert SignInRule.session(password, user(local_login_enabled: true), @sso) == :allow

    for method <- [:oidc, :gateway], do: assert(SignInRule.session(%{auth_method: method}, user(), @sso) == :allow)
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
