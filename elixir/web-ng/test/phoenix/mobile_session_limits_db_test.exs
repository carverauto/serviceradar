defmodule ServiceRadarWebNGWeb.MobileSessionLimitsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Repo
  alias ServiceRadar.Security.Events

  @moduletag :web_ng_shared_fixture_db

  setup do
    on_exit(fn -> Events.flush() end)
    previous = Application.get_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> true end)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, previous),
        else: Application.delete_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    end)

    %{user: viewer_user_fixture()}
  end

  test "a shorter idle limit ends existing sign-ins unused for longer, and only those", %{user: user} do
    {unused, unused_tokens} = sign_in(user, installation())
    {used, used_tokens} = sign_in(user, installation(device_name: "Test tablet"))
    age_sign_in(unused, 72)
    age_sign_in(used, 24)

    set_limits(%{mobile_idle_days: 2})

    assert refresh(unused_tokens.refresh_token) == {:error, :invalid_grant}
    assert {:ok, _} = refresh(used_tokens.refresh_token)
  end

  test "a shorter total limit ends a sign-in that is still in use", %{user: user} do
    {grant, first} = sign_in(user, installation())
    age_sign_in(grant, 10 * 24)
    {:ok, second} = refresh(first.refresh_token)

    set_limits(%{mobile_idle_days: 7, mobile_absolute_days: 7})

    assert refresh(second.refresh_token) == {:error, :invalid_grant}
  end

  test "the limit for SSO without an IdP refresh token applies to that case alone", %{user: user} do
    {unchecked, unchecked_tokens} = sign_in(user, installation(), sso([]))
    {checked, checked_tokens} = sign_in(user, installation(), sso(idp_refresh_token: "synthetic"))
    age_sign_in(unchecked, 3)
    age_sign_in(checked, 3)

    set_limits(%{mobile_unverified_sso_hours: 2})

    assert refresh(unchecked_tokens.refresh_token) == {:error, :invalid_grant}
    assert {:ok, _} = refresh(checked_tokens.refresh_token)
  end

  test "a longer limit does not revive an expired sign-in", %{user: user} do
    set_limits(%{mobile_idle_days: 1})
    {grant, tokens} = sign_in(user, installation())
    age_sign_in(grant, 48)

    set_limits(%{mobile_idle_days: 30})

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
  end

  test "while the limits cannot be read nothing is issued, and the app keeps its token", %{user: user} do
    {grant, tokens} = sign_in(user, installation())

    Repo.query!("ALTER TABLE platform.auth_settings RENAME COLUMN mobile_idle_days TO unreadable")
    assert refresh(tokens.refresh_token) == {:error, :temporarily_unavailable}
    Repo.query!("ALTER TABLE platform.auth_settings RENAME COLUMN unreadable TO mobile_idle_days")

    refute reload(grant).revoked_at
    assert {:ok, _} = refresh(tokens.refresh_token)
  end
end
