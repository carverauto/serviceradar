defmodule ServiceRadarWebNGWeb.Auth.PasskeySerializationDbTest do
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadar.Identity.Passkeys
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.Events
  alias ServiceRadarWebNG.Auth.Passkeys, as: Policy
  alias ServiceRadarWebNG.Auth.Passkeys.WebAuthn
  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNG.OAuth.SessionLimits

  @moduletag :web_ng_shared_fixture_db
  # Independent database connections model separate web replicas.
  @moduletag sandbox: :unboxed
  @method %{auth_method: :passkey}

  test "exactly one of two independent claimants gets the saved challenge" do
    browser = :crypto.strong_rand_bytes(32)
    {:ok, rp} = WebAuthn.relying_party(scheme: "https", host: "monitor.example.org")
    {:ok, _, expected} = WebAuthn.authentication_options(rp)

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.passkey_challenges WHERE session_digest = $1", [:crypto.hash(:sha256, browser)])
    end)

    assert {:ok, _} = Passkeys.start(browser, :authentication, expected)
    parent = self()

    actions =
      for _ <- 1..2 do
        Task.async(fn ->
          Repo.transaction(fn ->
            send(parent, {:ready, self()})
            assert_receive :claim, 10_000
            Passkeys.consume(browser, :authentication)
          end)
        end)
      end

    for %{pid: pid} <- actions, do: assert_receive({:ready, ^pid}, 10_000)
    for %{pid: pid} <- actions, do: send(pid, :claim)
    results = Task.await_many(actions, 10_000)
    assert Enum.count(results, &match?({:ok, {:ok, %{expected: ^expected}}}, &1)) == 1
    assert Enum.count(results, &match?({:ok, {:error, :expired}}, &1)) == 1
  end

  test "an account writer cannot pass an in-progress enrollment or assertion" do
    user = user_fixture()
    parent = self()

    lock =
      Task.async(fn ->
        Passkeys.locked(user.id, fn _user ->
          send(parent, :locked)
          assert_receive :done, 10_000
          :done
        end)
      end)

    assert_receive :locked, 10_000
    sql = "SELECT id FROM platform.ng_users WHERE id = $1 FOR NO KEY UPDATE NOWAIT"
    id = Ecto.UUID.dump!(user.id)
    assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} = Repo.query(sql, [id])
    send(lock.pid, :done)
    assert Task.await(lock, 10_000) == {:ok, :done}
    assert {:ok, %{rows: [[^id]]}} = Repo.query(sql, [id])
  end

  describe "changes to persisted passkey policy" do
    setup do
      restore_sign_in_policy_on_exit()
      configure_passkey_origin()
      original = Ash.read_one!(AuthSettings, actor: system_actor())
      user = put_local_login(admin_user_fixture(), true)
      settings = enable_policy(original)
      on_exit(fn -> restore_policy(original, settings) end)
      on_exit(fn -> delete_sign_ins(user.id) end)
      assert Policy.decide(user) == :allow
      %{user: user, settings: settings}
    end

    test "socket listeners only hear a policy change once its transaction commits", %{settings: settings} do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, "auth_settings:changed")

      assert {:error, _} =
               NotificationQueue.transact(AuthSettings, fn ->
                 disable(settings)
                 {:error, :abort}
               end)

      assert {:ok, %{passkeys_enabled: true}} = Policy.settings()
      refute_received {:auth_settings_updated, %{passkeys_enabled: false}}

      assert {:ok, :ok} =
               NotificationQueue.transact(AuthSettings, fn ->
                 disable(settings)
                 refute_received {:auth_settings_updated, %{passkeys_enabled: false}}
                 :ok
               end)

      assert_receive {:auth_settings_updated, %{passkeys_enabled: false}}
      assert {:ok, %{passkeys_enabled: false}} = Policy.settings()
    end

    test "an approval blocked on the account sees the committed disable", ctx do
      phone = installation()

      result =
        disable_while_waiting(ctx.settings, "ng_users", ctx.user.id, fn ->
          Server.complete_authorization(ctx.user, phone.params, @method)
        end)

      assert {:error, :local_login_denied} = result

      assert [] ==
               Repo.query!("SELECT id FROM platform.mcp_oauth_grants WHERE installation_id = $1", [
                 Ecto.UUID.dump!(phone.id)
               ]).rows
    end

    test "an approval whose passkey policy read times out is temporarily unavailable and stores nothing", ctx do
      phone = installation()

      result =
        lock_settings_while(ctx.settings, fn ->
          Server.complete_authorization(ctx.user, phone.params, @method)
        end)

      assert result == {:error, :revocation_unavailable}

      assert [] ==
               Repo.query!("SELECT id FROM platform.mcp_oauth_grants WHERE installation_id = $1", [
                 Ecto.UUID.dump!(phone.id)
               ]).rows

      assert {:ok, _grant, _url} = Server.complete_authorization(ctx.user, phone.params, @method)
    end

    test "a code exchange blocked on the grant sees the committed disable", ctx do
      phone = installation()
      {:ok, grant, url} = Server.complete_authorization(ctx.user, phone.params, @method)

      result =
        disable_while_waiting(ctx.settings, "mcp_oauth_grants", grant.id, fn ->
          Server.exchange_code(code_params(code(url), phone))
        end)

      assert {:error, :invalid_grant} = result
      assert reload(grant).revoked_at
      assert usable_refresh_tokens(grant) == 0
    end

    for client <- [:mobile, :mcp] do
      test "#{client} refresh blocked on the grant sees the committed disable", ctx do
        {grant, refresh} = issue(ctx.user, unquote(client))
        result = disable_while_waiting(ctx.settings, "mcp_oauth_grants", grant.id, refresh)
        assert {:error, :invalid_grant} = result
        assert reload(grant).revoked_at
        assert usable_refresh_tokens(grant) == 0
      end

      test "#{client} settings read failure preserves the exact grant and refresh token", ctx do
        {grant, refresh} = issue(ctx.user, unquote(client))
        assert [{_id, nil, nil}] = before = tokens(grant)
        assert {:error, :temporarily_unavailable} = unavailable(ctx.settings, grant, refresh)
        refute reload(grant).revoked_at
        assert tokens(grant) == before
        assert {:ok, _rotated} = refresh.()
        refute tokens(grant) == before
      end
    end
  end

  defp enable_policy(nil), do: AuthSettings.create!(%{passkeys_enabled: true}, actor: system_actor())

  defp enable_policy(original), do: AuthSettings.update!(original, %{passkeys_enabled: true}, actor: system_actor())

  defp restore_policy(nil, settings) do
    Repo.query!("DELETE FROM platform.auth_settings WHERE id = $1", [Ecto.UUID.dump!(settings.id)])
  end

  defp restore_policy(original, _settings) do
    settings = Ash.get!(AuthSettings, original.id, actor: system_actor())
    AuthSettings.update!(settings, %{passkeys_enabled: original.passkeys_enabled}, actor: system_actor())
  end

  defp disable(settings) do
    AuthSettings.update!(settings, %{passkeys_enabled: false}, actor: system_actor())
  end

  defp delete_sign_ins(user_id) do
    Events.flush()
    Repo.query!("DELETE FROM platform.security_events WHERE actor_id = $1", [user_id])

    for table <- ~w(mcp_oauth_codes mcp_oauth_refresh_tokens mcp_oauth_grants user_auth_events) do
      Repo.query!("DELETE FROM platform." <> table <> " WHERE user_id = $1", [Ecto.UUID.dump!(user_id)])
    end
  end

  defp issue(user, :mobile) do
    {grant, tokens} = sign_in(user, installation(), @method)
    {grant, fn -> refresh(tokens.refresh_token) end}
  end

  defp issue(user, :mcp) do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous) end)
    {:ok, tokens} = mcp_sign_in(user, @method)
    {:ok, id} = Server.known_refresh(tokens.refresh_token)
    grant = McpOAuthGrant.get_by_id!(id, actor: system_actor())
    {grant, fn -> Server.refresh(%{"refresh_token" => tokens.refresh_token}) end}
  end

  defp tokens(grant) do
    grant.id
    |> McpOAuthRefreshToken.list_by_grant!(actor: system_actor())
    |> Enum.map(&{&1.id, &1.revoked_at, &1.replaced_by_id})
  end

  # A plain session-limits read still works. Only the passkey policy check
  # has to wait for this writer. Refresh runs on its own connection and commits
  # or rolls back by itself, so the test cannot undo an accidental rotation.
  defp unavailable(settings, grant, refresh) do
    lock_settings_while(settings, fn ->
      {:ok, client} = Client.fetch(grant.client_id)
      assert {:ok, _} = SessionLimits.put_current(client)
      refresh.()
    end)
  end

  defp lock_settings_while(settings, fun) do
    {:ok, result} =
      Repo.transaction(fn ->
        lock_row("auth_settings", settings.id)

        task =
          Task.async(fn ->
            Repo.checkout(fn ->
              with_lock_timeout(fun)
            end)
          end)

        Task.await(task, 10_000)
      end)

    result
  end

  defp with_lock_timeout(fun) do
    %{rows: [[prior]]} = Repo.query!("SHOW lock_timeout")
    Repo.query!("SET lock_timeout = '250ms'")

    try do
      fun.()
    after
      Repo.query!("SELECT set_config('lock_timeout', $1, false)", [prior])
    end
  end

  defp disable_while_waiting(settings, table, id, fun) do
    parent = self()

    {:ok, task} =
      NotificationQueue.transact(AuthSettings, fn ->
        lock_row(table, id)

        task =
          Task.async(fn ->
            Repo.checkout(fn ->
              %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:backend, pid})
              fun.()
            end)
          end)

        assert_receive {:backend, pid}, 5_000
        wait_until_blocked(pid, System.monotonic_time(:millisecond) + 5_000)
        disable(settings)
        task
      end)

    Task.await(task, 10_000)
  end

  defp lock_row(table, id) do
    sql = "SELECT id FROM platform." <> table <> " WHERE id = $1 FOR UPDATE"
    assert %{num_rows: 1} = Repo.query!(sql, [Ecto.UUID.dump!(id)])
  end

  defp wait_until_blocked(pid, deadline) do
    %{rows: [[blocked]]} = Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1::int))", [pid])

    if !blocked do
      assert System.monotonic_time(:millisecond) < deadline, "request did not block on the held row"
      Process.sleep(10)
      wait_until_blocked(pid, deadline)
    end
  end
end
