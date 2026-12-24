defmodule ServiceRadarWebNGWeb.Auth.PasswordResetSessionsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.MobileOAuthHelpers
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias Phoenix.Socket.Broadcast
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserAuthEvent
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadarWebNG.Auth.Guardian

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @password "test_password_123!"
  @new_password "test_password_456!"

  setup do
    restore_sign_in_policy_on_exit()
    put_auth_mode(:active_sso)
    %{user: viewer_user_fixture()}
  end

  describe "a reset by link" do
    test "ends the account's sessions, app sign-ins and tokens, and nobody else's", %{user: user} do
      other = viewer_user_fixture()
      signed_in = everything(user)
      signed_in_other = everything(other)
      watch_sockets(user)

      assert reset(reset_link(user)).status == 302

      assert ended?(signed_in)
      assert_received %Broadcast{event: "disconnect"}
      refute ended?(signed_in_other)
    end

    test "is recorded with where it came from", %{user: user} do
      conn = put_req_header(%{build_conn() | remote_ip: {192, 0, 2, 10}}, "user-agent", "example-browser/1.0")
      reset(conn, reset_link(user), @new_password)

      assert [event] =
               UserAuthEvent
               |> Ash.Query.filter(user_id == ^user.id and event_type == "password_reset")
               |> Ash.read!(actor: system_actor())

      assert {event.ip, event.user_agent} == {"192.0.2.10", "example-browser/1.0"}
    end

    test "works once", %{user: user} do
      link = reset_link(user)
      reset(link)

      assert refused_link?(reset(link, "test_password_789!"))
      assert refused_link?(get(build_conn(), "/auth/password-reset/#{link}"))
      assert password?(user, @new_password)
    end

    test "ends the other links of the account", %{user: user} do
      earlier = reset_link(user)
      reset(reset_link(user))

      assert refused_link?(reset(earlier, "test_password_789!"))
      assert password?(user, @new_password)
    end

    test "survives a password that is not accepted", %{user: user} do
      link = reset_link(user)

      assert redirected_to(reset(link, "short")) == "/auth/password-reset/#{link}"
      assert password?(user, @password)

      reset(link)
      assert password?(user, @new_password)
    end

    test "signs nobody in, and the form then asks whether the account may use a password", %{user: user} do
      conn = reset(reset_link(user))

      assert redirected_to(conn) == "/users/log-in"
      assert is_nil(get_session(conn, "user_token"))
      assert get_session(sign_in_form(user), "user_token")

      put_local_login(user, false)
      assert is_nil(get_session(sign_in_form(user), "user_token"))
    end

    test "signs out whoever is signed in in that browser", %{user: user} do
      conn = build_conn() |> log_in_user(viewer_user_fixture()) |> reset(reset_link(user), @new_password)

      assert redirected_to(conn) == "/"
      assert is_nil(get_session(conn, "user_token"))
    end

    test "lets its browser sign in while others lock the account", %{user: user} do
      expires_at = DateTime.shift(DateTime.utc_now(), hour: 1)
      lockout = %{actor_id: to_string(user.email), reason: "test", expires_at: expires_at}
      AuthLockout.lock_actor!(lockout, actor: system_actor())

      browser = reset(reset_link(user))

      assert get_session(sign_in_form(recycle(browser), user), "user_token")
      assert is_nil(get_session(sign_in_form(user), "user_token"))
    end
  end

  test "a password change ends the reset links sent before", %{user: user} do
    link = reset_link(user)
    attrs = %{current_password: @password, password: @new_password, password_confirmation: @new_password}
    user |> Ash.Changeset.for_update(:change_password, attrs, actor: system_actor()) |> Ash.update!()

    assert refused_link?(reset(link, "test_password_789!"))
    assert password?(user, @new_password)
  end

  test "a password set by an administrator ends the account's sessions, app sign-ins and tokens", %{user: user} do
    signed_in = everything(user)
    watch_sockets(user)

    {:ok, view, _html} = build_conn() |> log_in_user(admin_user_fixture()) |> live("/settings/auth/users/#{user.id}")
    render_click(view, "open_password_modal")
    view |> form("#set-password-form", %{"password" => %{"password" => @new_password}}) |> render_submit()

    assert ended?(signed_in)
    assert_received %Broadcast{event: "disconnect"}
    assert password?(user, @new_password)
  end

  # A browser session, a CLI token and an app sign-in.
  defp everything(user) do
    {:ok, access, _claims} = Guardian.create_access_token(user)
    {:ok, session_refresh, _claims} = Guardian.create_refresh_token(user)
    {:ok, cli, _claims} = Guardian.create_api_token(user, ttl: {30, :day})
    {_grant, app} = sign_in(user, installation())

    [{access, "access"}, {session_refresh, "refresh"}, {cli, "api"}, {app.access_token, "api"}]
  end

  defp ended?(tokens) do
    results = Enum.map(tokens, fn {token, type} -> elem(Guardian.verify_token(token, token_type: type), 0) end)
    assert results |> Enum.uniq() |> length() == 1
    hd(results) == :error
  end

  defp watch_sockets(user), do: Phoenix.PubSub.subscribe(ServiceRadarWebNG.PubSub, "users_sessions:#{user.id}")

  defp reset_link(user) do
    {:ok, token, _claims} = Guardian.create_access_token(user, token_type: "reset", ttl: {1, :hour})
    token
  end

  defp reset(link, password \\ @new_password), do: reset(build_conn(), link, password)

  defp reset(conn, link, password) do
    put(conn, "/auth/password-reset/#{link}", %{
      "user" => %{"password" => password, "password_confirmation" => password}
    })
  end

  defp refused_link?(conn) do
    redirected_to(conn) == "/users/log-in" and
      Phoenix.Flash.get(conn.assigns.flash, :error) =~ "invalid or has expired"
  end

  defp sign_in_form(conn \\ build_conn(), user) do
    conn
    |> put_req_header("accept", "text/html")
    |> post("/auth/sign-in", %{"user" => %{"email" => to_string(user.email), "password" => @new_password}})
  end

  defp password?(user, password), do: match?({:ok, _user}, User.authenticate(user.email, password, actor: system_actor()))
end
