defmodule ServiceRadarWebNGWeb.Auth.LoginPolicyTest do
  # async: false — the break-glass switch is read from global application env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ServiceRadarWebNG.OAuth.SignInRule
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy
  alias ServiceRadarWebNGWeb.Auth.PasswordReset

  # Pure unit test — no database required.
  @moduletag :db_free

  @app :serviceradar_web_ng

  setup do
    original = Application.get_env(@app, :auth, [])
    on_exit(fn -> Application.put_env(@app, :auth, original) end)
    :ok
  end

  defp set_auth(opts), do: Application.put_env(@app, :auth, opts)

  defp user(hashed_password, local_login_enabled),
    do: %{hashed_password: hashed_password, local_login_enabled: local_login_enabled}

  @password_only %{is_enabled: true, mode: :password_only}
  @sso_disabled %{is_enabled: false, mode: :active_sso}
  @active_sso %{is_enabled: true, mode: :active_sso}
  @passive_proxy %{is_enabled: true, mode: :passive_proxy}

  describe "break-glass env switch (always wins, checked first)" do
    setup do
      set_auth(force_local_login: true, disable_sso: false)
      :ok
    end

    test "permits local login under every mode for an account with a password" do
      hp = "$2b$hash"

      for settings <- [@password_only, @sso_disabled, @active_sso, @passive_proxy, nil],
          enabled <- [true, false] do
        assert LoginPolicy.local_login_allowed?(user(hp, enabled), settings),
               "expected allow for settings=#{inspect(settings)} enabled=#{enabled}"
      end
    end

    test "force_local_login?/0 reflects the switch" do
      assert LoginPolicy.force_local_login?()
    end
  end

  describe "break-glass off" do
    setup do
      set_auth(force_local_login: false, disable_sso: false)
      :ok
    end

    test "denies an account with no password hash regardless of mode/flag" do
      for settings <- [@password_only, @sso_disabled, @active_sso, @passive_proxy, nil],
          enabled <- [true, false] do
        refute LoginPolicy.local_login_allowed?(user(nil, enabled), settings),
               "expected deny (no password) for settings=#{inspect(settings)} enabled=#{enabled}"
      end
    end

    test "password_only mode allows any account with a password" do
      hp = "$2b$hash"

      for settings <- [@password_only, @sso_disabled], enabled <- [true, false] do
        assert LoginPolicy.local_login_allowed?(user(hp, enabled), settings),
               "expected allow for settings=#{inspect(settings)} enabled=#{enabled}"
      end
    end

    test "SSO modes allow only opted-in accounts" do
      hp = "$2b$hash"

      for settings <- [@active_sso, @passive_proxy] do
        assert LoginPolicy.local_login_allowed?(user(hp, true), settings)
        refute LoginPolicy.local_login_allowed?(user(hp, false), settings)
      end
    end

    test "fail-closed: nil settings deny a non-opted-in account but allow an opted-in one" do
      hp = "$2b$hash"
      refute LoginPolicy.local_login_allowed?(user(hp, false), nil)
      assert LoginPolicy.local_login_allowed?(user(hp, true), nil)
    end

    test "force_local_login?/0 is false" do
      refute LoginPolicy.force_local_login?()
    end
  end

  describe "full matrix (env off): hashed_password nil takes precedence over mode/flag" do
    setup do
      set_auth(force_local_login: false, disable_sso: false)
      :ok
    end

    test "every combination matches the documented order" do
      for settings <- [@password_only, @sso_disabled, @active_sso, @passive_proxy, nil],
          enabled <- [true, false],
          hp <- [nil, "$2b$hash"] do
        expected =
          cond do
            is_nil(hp) -> false
            settings in [@password_only, @sso_disabled] -> true
            enabled -> true
            true -> false
          end

        assert LoginPolicy.local_login_allowed?(user(hp, enabled), settings) == expected,
               "settings=#{inspect(settings)} enabled=#{enabled} hp=#{inspect(hp)} expected=#{expected}"
      end
    end
  end

  describe "decide/2" do
    setup do
      set_auth(force_local_login: false, disable_sso: false)
      :ok
    end

    test "answers from settings that were read" do
      assert LoginPolicy.decide(user("$2b$hash", false), {:ok, @password_only}) == :allow
      assert LoginPolicy.decide(user("$2b$hash", true), {:ok, @active_sso}) == :allow
      assert LoginPolicy.decide(user("$2b$hash", false), {:ok, @active_sso}) == :deny
      assert LoginPolicy.decide(user(nil, true), {:ok, @password_only}) == :deny
    end

    test "settings never saved are an answer; settings that cannot be read are none" do
      assert LoginPolicy.decide(user("$2b$hash", false), {:error, :not_configured}) == :deny
      assert LoginPolicy.decide(user("$2b$hash", false), {:error, :load_failed}) == :undecided
      assert LoginPolicy.decide(user("$2b$hash", true), {:error, :load_failed}) == :allow
    end

    test "break glass needs no settings" do
      set_auth(force_local_login: true, disable_sso: false)
      assert LoginPolicy.decide(user("$2b$hash", false), {:error, :load_failed}) == :allow
    end
  end

  describe "decide/1" do
    setup do
      {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

      if is_nil(Process.whereis(ServiceRadar.PubSub)),
        do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})

      if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)

      previous = Application.get_env(@app, :auth_settings_loader)

      on_exit(fn ->
        if previous,
          do: Application.put_env(@app, :auth_settings_loader, previous),
          else: Application.delete_env(@app, :auth_settings_loader)

        forget_settings()
      end)
    end

    test "decides with the settings of the moment" do
      set_auth(force_local_login: false, disable_sso: false)

      load_with(fn -> {:ok, @active_sso} end)
      assert LoginPolicy.decide(user("$2b$hash", false)) == :deny

      load_with(fn -> {:ok, @password_only} end)
      assert LoginPolicy.decide(user("$2b$hash", false)) == :allow
    end

    test "a read that raises or exits leaves the account undecided, unless it has local sign-in" do
      set_auth(force_local_login: false, disable_sso: false)

      for loader <- [fn -> raise "unreachable" end, fn -> exit(:timeout) end] do
        load_with(loader)
        assert capture_log(fn -> assert LoginPolicy.decide(user("$2b$hash", false)) == :undecided end) =~ "auth_settings"
        # The next read is a new one, and does not wait for the one that failed.
        assert capture_log(fn -> assert LoginPolicy.decide(user("$2b$hash", true)) == :allow end) =~ "auth_settings"
      end
    end

    test "break glass reads no settings" do
      test = self()
      set_auth(force_local_login: true, disable_sso: false)

      load_with(fn ->
        send(test, :read)
        {:error, :unreachable}
      end)

      assert LoginPolicy.decide(user("$2b$hash", false)) == :allow
      refute_received :read
    end

    test "under break glass the rule's callers read no settings, and password recovery still does" do
      test = self()
      set_auth(force_local_login: true, disable_sso: false)

      load_with(fn ->
        send(test, :read)
        {:ok, @active_sso}
      end)

      for settings <- [LoginPolicy.settings(), SignInRule.settings()] do
        assert LoginPolicy.decide(user("$2b$hash", false), settings) == :allow
      end

      refute_received :read

      refute PasswordReset.permitted?(user("$2b$hash", false))
      assert_received :read
    end

    defp load_with(loader) do
      Application.put_env(@app, :auth_settings_loader, loader)
      forget_settings()
    end

    defp forget_settings do
      if :ets.whereis(ConfigCache) != :undefined, do: :ets.delete(ConfigCache, :auth_settings)
      :ok
    end
  end

  describe "disable_sso?/0" do
    test "disable_sso? reflects the switch" do
      set_auth(force_local_login: false, disable_sso: true)
      assert LoginPolicy.disable_sso?()

      set_auth(force_local_login: false, disable_sso: false)
      refute LoginPolicy.disable_sso?()
    end
  end
end
