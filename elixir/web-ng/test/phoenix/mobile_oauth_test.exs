defmodule ServiceRadarWebNGWeb.MobileOAuthTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous_flag = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    previous_checker = Application.get_env(:serviceradar_web_ng, :mcp_idp_session_checker)
    previous_logout = Application.get_env(:serviceradar_web_ng, :mcp_logout_token_verifier)

    # Mobile sign-in must not depend on MCP.
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, false)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous_flag)
      restore_env(:mcp_idp_session_checker, previous_checker)
      restore_env(:mcp_logout_token_verifier, previous_logout)
    end)

    %{user: viewer_user_fixture()}
  end

  describe "signing in" do
    test "a signed-out browser goes to the normal log-in page and back to consent" do
      conn = get(build_conn(), "/oauth/authorize", installation().params)

      assert redirected_to(conn) == "/users/log-in"
      assert get_session(conn, :user_return_to) == "/oauth/consent"
    end

    test "a user without MCP access approves and gets working tokens", %{user: user} do
      phone = installation(device_name: "Test <phone>")
      conn = build_conn() |> log_in_user(user) |> get("/oauth/authorize", phone.params)
      assert redirected_to(conn) == "/oauth/consent"

      {:ok, view, html} = live(conn, ~p"/oauth/consent")
      assert html =~ "Sign in to the ServiceRadar app"
      assert html =~ to_string(user.email)
      assert html =~ "Test &lt;phone&gt;"

      {:error, {:redirect, %{to: url}}} = render_click(view, "approve", %{})
      assert String.starts_with?(url, redirect() <> "?")

      tokens = "/oauth/token" |> token_post(code_params(code(url), phone)) |> json_response(200)
      assert tokens["scope"] == "mobile"
      assert is_binary(tokens["refresh_token"])

      # The query controller answered, so the token passed every plug before it.
      query = tokens["access_token"] |> bearer() |> post("/api/query", %{}) |> json_response(400)
      assert query["error"] =~ "query"
    end

    test "denying returns the error to the app", %{user: user} do
      conn = build_conn() |> log_in_user(user) |> get("/oauth/authorize", installation().params)
      {:ok, view, _html} = live(conn, ~p"/oauth/consent")

      {:error, {:redirect, %{to: url}}} = render_click(view, "deny", %{})
      assert String.starts_with?(url, redirect() <> "?")
      assert url =~ "error=access_denied"
    end

    test "consent is shown again although a grant exists", %{user: user} do
      phone = installation()
      sign_in(user, phone)

      conn = build_conn() |> log_in_user(user) |> get("/oauth/authorize", phone.params)
      assert redirected_to(conn) == "/oauth/consent"
      assert {:ok, _view, html} = live(conn, ~p"/oauth/consent")
      assert html =~ "Approve"
    end

    test "a finished request cannot be approved again", %{user: user} do
      phone = installation()
      {grant, tokens} = sign_in(user, phone)

      assert Server.complete_authorization(user, phone.params, %{auth_method: :password}) ==
               {:error, :already_completed}

      refute reload(grant).revoked_at
      refute rejected?(tokens.access_token)
    end

    test "MCP sign-in stays off while MCP is disabled", %{user: user} do
      params = %{installation().params | "client_id" => "serviceradar-mcp", "redirect_uri" => "http://127.0.0.1:4/cb"}
      conn = build_conn() |> log_in_user(user) |> get("/oauth/authorize", params)
      assert json_response(conn, 404)
    end
  end

  describe "a mobile token" do
    test "is refused outside its routes even for an administrator" do
      {_grant, tokens} = sign_in(admin_user_fixture(), installation())

      for path <- ["/api/admin/plugins", "/api/admin/users", "/api/v2/alerts"] do
        conn = tokens.access_token |> bearer() |> get(path)
        assert json_response(conn, 403)["error"] == "insufficient_scope"
      end
    end
  end

  describe "revocation" do
    test "ends one device's access token at once and leaves the other signed in", %{user: user} do
      {phone, phone_tokens} = sign_in(user, installation())
      {_tablet, tablet_tokens} = sign_in(user, installation(device_name: "Test tablet"))
      refute rejected?(phone_tokens.access_token)

      conn = token_post("/oauth/revoke", %{"client_id" => client_id(), "token" => phone_tokens.refresh_token})
      assert response(conn, 200) == ""

      assert reload(phone).revoked_at
      assert rejected?(phone_tokens.access_token)
      assert refresh(phone_tokens.refresh_token) == {:error, :invalid_grant}

      refute rejected?(tablet_tokens.access_token)
      assert {:ok, _} = refresh(tablet_tokens.refresh_token)
    end

    test "accepts an access token", %{user: user} do
      {grant, tokens} = sign_in(user, installation())
      conn = token_post("/oauth/revoke", %{"client_id" => client_id(), "token" => tokens.access_token})

      assert response(conn, 200) == ""
      assert reload(grant).revoked_at
    end

    test "answers 200 for an unknown token and does nothing for another client's", %{user: user} do
      {grant, tokens} = sign_in(user, installation())

      assert "/oauth/revoke" |> token_post(%{"client_id" => client_id(), "token" => "unknown"}) |> response(200)

      assert "/oauth/revoke"
             |> token_post(%{"client_id" => "serviceradar-mcp", "token" => tokens.refresh_token})
             |> response(200)

      refute reload(grant).revoked_at
    end

    test "signing in again on an installation replaces its earlier sign-in", %{user: user} do
      phone = installation()
      {first, first_tokens} = sign_in(user, phone)
      {second, second_tokens} = sign_in(user, installation(id: phone.id))

      assert reload(first).revoked_at
      assert rejected?(first_tokens.access_token)
      refute reload(second).revoked_at
      refute rejected?(second_tokens.access_token)
    end
  end

  describe "an account change" do
    test "ends the user's app sign-ins, and nobody else's", %{user: user} do
      other = viewer_user_fixture()
      {other_grant, _} = sign_in(other, installation())

      for {action, attrs} <- [
            {:change_password,
             %{
               current_password: "test_password_123!",
               password: "test_password_456!",
               password_confirmation: "test_password_456!"
             }},
            {:admin_set_password, %{password: "test_password_789!"}},
            {:deactivate, %{}}
          ] do
        {grant, tokens} = sign_in(user, installation())
        refute rejected?(tokens.access_token)

        user |> Ash.Changeset.for_update(action, attrs, actor: system_actor()) |> Ash.update!()

        assert reload(grant).revoked_at, "expected #{action} to end the grant"
        assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
        assert rejected?(tokens.access_token)
      end

      refute reload(other_grant).revoked_at
    end
  end

  describe "SSO" do
    test "an IdP session ending elsewhere revokes the grant while MCP is off", %{user: user} do
      Application.put_env(:serviceradar_web_ng, :mcp_logout_token_verifier, fn _ ->
        {:ok, %{"iss" => "https://idp.example.com", "sid" => "sid-mobile"}}
      end)

      {grant, tokens} = sign_in(user, installation(), sso(idp_sid: "sid-mobile"))
      conn = post(build_conn(), "/oauth/backchannel-logout", %{"logout_token" => "unused"})

      assert response(conn, 200) == ""
      assert reload(grant).revoked_at
      assert rejected?(tokens.access_token)
    end

    test "without an IdP refresh token the app can still refresh, and no IdP is asked", %{user: user} do
      Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> flunk("nothing to check") end)

      {_grant, tokens} = sign_in(user, installation(), sso([]))
      assert {:ok, %{refresh_token: _}} = refresh(tokens.refresh_token)
    end

    test "a refresh the IdP refuses ends the grant", %{user: user} do
      Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn _ -> false end)

      {grant, tokens} = sign_in(user, installation(), sso(idp_refresh_token: "synthetic"))
      assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
      assert reload(grant).revoked_at
    end

    test "a retry that overlaps its first attempt never sends a single-use IdP token twice", %{user: user} do
      {grant, tokens} = sign_in(user, installation(), sso(idp_refresh_token: "idp-0"))
      parent = self()

      Application.put_env(:serviceradar_web_ng, :mcp_idp_session_checker, fn grant ->
        send(parent, {:idp_asked, self(), grant.idp_refresh_token})
        receive do: ({:idp_answers, answer} -> answer)
      end)

      attempts = for _ <- 1..2, do: Task.async(fn -> refresh(tokens.refresh_token) end)

      assert_receive {:idp_asked, first, "idp-0"}, 5_000
      # The other attempt waits instead of asking.
      refute_receive {:idp_asked, _, _}, 600
      send(first, {:idp_answers, {:ok, "idp-1"}})

      # It may ask once the first has stored the new IdP token, but only with that one.
      {results, asked} = serve_idp(attempts, [], [], System.monotonic_time(:millisecond) + 15_000)

      assert asked in [[], ["idp-1"]]
      assert [{:ok, _}, {:ok, _}] = results
      refute reload(grant).revoked_at
      assert usable_refresh_tokens(grant) == 1
    end
  end

  # Answers every later IdP call until each attempt has replied or the deadline passes.
  defp serve_idp(tasks, results, asked, _deadline) when length(results) == length(tasks), do: {results, asked}

  defp serve_idp(tasks, results, asked, deadline) do
    refs = Enum.map(tasks, & &1.ref)

    receive do
      {:idp_asked, pid, token} ->
        send(pid, {:idp_answers, {:ok, "idp-#{length(asked) + 2}"}})
        serve_idp(tasks, results, asked ++ [token], deadline)

      {ref, result} when is_reference(ref) ->
        assert ref in refs
        Process.demonitor(ref, [:flush])
        serve_idp(tasks, [result | results], asked, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("the overlapping refreshes did not finish")
    end
  end

  # An invalid token is 401 before any scope or query handling; a live one gets past that.
  defp rejected?(token) do
    conn = token |> bearer() |> post("/api/query", %{})
    conn.status == 401
  end

  defp bearer(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")

  defp token_post(path, params), do: post(build_conn(), path, params)

  defp sso(attrs), do: Map.merge(%{auth_method: :oidc, idp_iss: "https://idp.example.com"}, Map.new(attrs))

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, value), do: Application.put_env(:serviceradar_web_ng, key, value)
end
