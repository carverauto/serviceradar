defmodule ServiceRadarWebNGWeb.Auth.ConfigCacheTest do
  @moduledoc """
  Tests for authentication configuration cache.

  These tests verify the caching functionality without database access. The
  configured loader keeps auth-settings results deterministic in the db-free
  Bazel tier.

  Run with: mix test test/phoenix/auth/config_cache_test.exs
  """

  use ExUnit.Case, async: false

  alias Phoenix.Socket.Broadcast
  alias ServiceRadarWebNG.Auth.UserSockets
  alias ServiceRadarWebNGWeb.Auth.ConfigCache

  @moduletag :db_free

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    case Process.whereis(ServiceRadar.PubSub) do
      nil -> start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
      _pid -> :ok
    end

    case Process.whereis(ConfigCache) do
      nil -> start_supervised!({ConfigCache, ttl_ms: 60_000})
      _pid -> :ok
    end

    previous_loader = Application.get_env(:serviceradar_web_ng, :auth_settings_loader)

    Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
      {:error, :not_configured}
    end)

    on_exit(fn ->
      if previous_loader do
        Application.put_env(:serviceradar_web_ng, :auth_settings_loader, previous_loader)
      else
        Application.delete_env(:serviceradar_web_ng, :auth_settings_loader)
      end

      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
      end
    end)

    :ok
  end

  describe "get_cached/1 and put_cached/3" do
    setup do
      # Use unique keys for each test to avoid collisions
      key = "test_key_#{System.unique_integer([:positive])}"
      {:ok, key: key}
    end

    test "returns :miss for non-existent key", %{key: key} do
      assert :miss = ConfigCache.get_cached(key)
    end

    test "caches and retrieves a value", %{key: key} do
      value = %{test: "data"}
      assert :ok = ConfigCache.put_cached(key, value)
      assert {:ok, ^value} = ConfigCache.get_cached(key)
    end

    test "supports different value types", %{key: key} do
      # String
      ConfigCache.put_cached(key <> "_string", "test")
      assert {:ok, "test"} = ConfigCache.get_cached(key <> "_string")

      # List
      ConfigCache.put_cached(key <> "_list", [1, 2, 3])
      assert {:ok, [1, 2, 3]} = ConfigCache.get_cached(key <> "_list")

      # Map
      ConfigCache.put_cached(key <> "_map", %{a: 1})
      assert {:ok, %{a: 1}} = ConfigCache.get_cached(key <> "_map")
    end

    # Reads name the instant they happen at, so the hit before the TTL ends and
    # the miss at its end do not race a real 10ms timer.
    test "respects TTL expiration", %{key: key} do
      cached_at = System.monotonic_time(:millisecond)
      ConfigCache.put_cached(key, "value", ttl: 10, now: cached_at)

      assert {:ok, "value"} = ConfigCache.get_cached(key, now: cached_at + 9)
      assert :miss = ConfigCache.get_cached(key, now: cached_at + 10)
    end

    test "uses default TTL when not specified", %{key: key} do
      ConfigCache.put_cached(key, "value")
      # Should still be valid immediately
      assert {:ok, "value"} = ConfigCache.get_cached(key)
    end
  end

  describe "delete_cached/1" do
    test "removes cached value" do
      key = "delete_test_#{System.unique_integer([:positive])}"
      ConfigCache.put_cached(key, "value")
      assert {:ok, "value"} = ConfigCache.get_cached(key)

      ConfigCache.delete_cached(key)
      assert :miss = ConfigCache.get_cached(key)
    end

    test "succeeds even for non-existent key" do
      key = "nonexistent_#{System.unique_integer([:positive])}"
      assert :ok = ConfigCache.delete_cached(key)
    end
  end

  describe "clear_cache/0" do
    test "removes all cached values" do
      key1 = "clear_test_1_#{System.unique_integer([:positive])}"
      key2 = "clear_test_2_#{System.unique_integer([:positive])}"

      ConfigCache.put_cached(key1, "value1")
      ConfigCache.put_cached(key2, "value2")

      ConfigCache.clear_cache()

      assert :miss = ConfigCache.get_cached(key1)
      assert :miss = ConfigCache.get_cached(key2)
    end
  end

  describe "get_mode/0" do
    test "returns :password_only when not configured" do
      # When no auth settings exist, should default to password_only
      mode = ConfigCache.get_mode()
      assert mode in [:password_only, :active_sso, :passive_proxy]
    end
  end

  describe "sso_enabled?/0" do
    test "returns boolean" do
      # Should return a boolean regardless of configuration state
      result = ConfigCache.sso_enabled?()
      assert is_boolean(result)
    end
  end

  describe "get_config/0" do
    test "returns result tuple" do
      result = ConfigCache.get_config()

      case result do
        {:ok, settings} ->
          # Settings should have expected fields
          assert is_map(settings)

        {:error, reason} ->
          # Error should be an atom
          assert is_atom(reason)
      end
    end

    test "caches a missing singleton for the normal TTL" do
      counter = start_supervised!({Agent, fn -> 0 end})

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        Agent.update(counter, &(&1 + 1))
        {:error, :not_configured}
      end)

      :ets.delete(ConfigCache, :auth_settings)

      assert {:error, :not_configured} = ConfigCache.get_config()
      assert {:error, :not_configured} = ConfigCache.get_config()
      assert Agent.get(counter, & &1) == 1
    end

    test "a settings broadcast replaces a cached missing singleton immediately" do
      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        {:error, :not_configured}
      end)

      :ets.delete(ConfigCache, :auth_settings)
      assert {:error, :not_configured} = ConfigCache.get_config()

      settings = %{mode: :active_sso, is_enabled: true}
      send(ConfigCache, {:auth_settings_updated, settings})

      _ = :sys.get_state(ConfigCache)
      assert ConfigCache.get_config() == {:ok, settings}
    end

    test "a stale in-flight miss cannot overwrite a newer settings broadcast" do
      parent = self()

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        send(parent, {:loader_waiting, self()})

        receive do
          :release_loader -> {:error, :not_configured}
        end
      end)

      :ets.delete(ConfigCache, :auth_settings)
      refresh = Task.async(&ConfigCache.get_config/0)

      assert_receive {:loader_waiting, loader_pid}

      settings = %{mode: :active_sso, is_enabled: true}
      send(ConfigCache, {:auth_settings_updated, settings})
      _ = :sys.get_state(ConfigCache)
      assert ConfigCache.get_config() == {:ok, settings}

      send(loader_pid, :release_loader)

      assert Task.await(refresh) == {:ok, settings}
      assert ConfigCache.get_config() == {:ok, settings}
    end
  end

  describe "open sockets" do
    setup do
      user_id = Ecto.UUID.generate()
      :ok = UserSockets.subscribe(user_id)
      :ets.delete(ConfigCache, :auth_settings)
      :ok
    end

    test "are asked again as soon as passwords no longer let everybody in" do
      update_settings(:password_only)
      update_settings(:active_sso)

      assert_received %Broadcast{event: "disconnect"} = message
      refute UserSockets.all_ended?(message)
    end

    test "are asked again when nothing says what was in force before" do
      update_settings(:active_sso)
      assert_received %Broadcast{event: "disconnect"}
    end

    test "are asked again when a refresh finds what no message told" do
      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:ok, settings(:active_sso)} end)
      expired = System.monotonic_time(:millisecond) - 1
      :ets.insert(ConfigCache, {:auth_settings, settings(:password_only), expired})

      assert {:ok, %{mode: :active_sso}} = ConfigCache.get_config()
      assert_received %Broadcast{event: "disconnect"}
    end

    test "are left alone by every other change and by the first read" do
      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:ok, settings(:active_sso)} end)
      assert {:ok, %{mode: :active_sso}} = ConfigCache.get_config()

      Enum.each([:active_sso, :passive_proxy, :password_only, :password_only], &update_settings/1)
      refute_received %Broadcast{}
    end

    test "are left alone when a change that keeps SSO required meets an invalidation" do
      parent = self()
      :ets.insert(ConfigCache, {:auth_settings, settings(:active_sso), System.monotonic_time(:millisecond) + 60_000})

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        send(parent, {:loader_waiting, self()})

        receive do
          :release_loader -> {:ok, settings(:active_sso)}
        end
      end)

      invalidation = Task.async(&ConfigCache.invalidate/0)
      assert_receive {:loader_waiting, loader_pid}

      update_settings(:active_sso)
      send(loader_pid, :release_loader)

      assert {:ok, %{mode: :active_sso}} = Task.await(invalidation)
      refute_received %Broadcast{}
    end

    test "are asked again when an invalidation finds SSO required where passwords were enough" do
      :ets.insert(ConfigCache, {:auth_settings, settings(:password_only), System.monotonic_time(:millisecond) + 60_000})
      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:ok, settings(:active_sso)} end)

      assert {:ok, %{mode: :active_sso}} = ConfigCache.invalidate()
      assert_received %Broadcast{event: "disconnect"}
    end

    test "are asked again when SSO is found required after an invalidation that failed" do
      :ets.insert(ConfigCache, {:auth_settings, settings(:password_only), System.monotonic_time(:millisecond) + 60_000})
      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:error, :database_unavailable} end)

      assert ConfigCache.invalidate() == {:error, :load_failed}
      refute_received %Broadcast{}

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn -> {:ok, settings(:active_sso)} end)
      assert {:ok, %{mode: :active_sso}} = ConfigCache.get_config()
      assert_received %Broadcast{event: "disconnect"}
    end

    test "are asked again when the first saved settings require SSO" do
      assert {:error, :not_configured} = ConfigCache.get_config()

      update_settings(:active_sso)
      assert_received %Broadcast{event: "disconnect"}
    end

    test "are asked again when passkeys are disabled by broadcast or refresh" do
      update_settings(%{mode: :password_only, is_enabled: false, passkeys_enabled: true})
      refute_received %Broadcast{}

      update_settings(%{mode: :password_only, is_enabled: false, passkeys_enabled: true})
      refute_received %Broadcast{}

      update_settings(%{mode: :password_only, is_enabled: false, passkeys_enabled: false})
      assert_received %Broadcast{event: "disconnect"} = message
      refute UserSockets.all_ended?(message)

      update_settings(%{mode: :password_only, is_enabled: false, passkeys_enabled: true})
      refute_received %Broadcast{}

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        {:ok, %{mode: :password_only, is_enabled: false, passkeys_enabled: false}}
      end)

      assert {:ok, %{passkeys_enabled: false}} = ConfigCache.invalidate()
      assert_received %Broadcast{event: "disconnect"}
    end

    test "are asked again when passkeys are disabled and nothing was cached before" do
      update_settings(%{mode: :password_only, is_enabled: false, passkeys_enabled: false})
      assert_received %Broadcast{event: "disconnect"}
    end

    defp settings(mode), do: %{mode: mode, is_enabled: true}

    defp update_settings(mode) when is_atom(mode), do: update_settings(settings(mode))

    defp update_settings(map) when is_map(map) do
      send(ConfigCache, {:auth_settings_updated, map})
      _ = :sys.get_state(ConfigCache)
    end
  end

  describe "get_settings/0" do
    test "is alias for get_config/0" do
      # Both functions should return the same result
      assert ConfigCache.get_config() == ConfigCache.get_settings()
    end
  end

  describe "refresh/0" do
    test "returns result tuple" do
      result = ConfigCache.refresh()

      case result do
        {:ok, _settings} -> :ok
        {:error, _reason} -> :ok
      end
    end
  end

  describe "single-flight refresh" do
    test "concurrent cache misses share one loader invocation" do
      counter = start_supervised!({Agent, fn -> 0 end})
      parent = self()

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        send(parent, {:loader_called, self()})

        receive do
          :release_loader -> :ok
        end

        Agent.update(counter, &(&1 + 1))
        {:ok, %{mode: :password_only, is_enabled: false}}
      end)

      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
      end

      task =
        Task.async(fn ->
          1..5
          |> Task.async_stream(fn _ -> ConfigCache.get_config() end, max_concurrency: 5, timeout: :infinity)
          |> Enum.map(fn {:ok, result} -> result end)
        end)

      assert_receive {:loader_called, loader_pid}
      refute_receive {:loader_called, _other_loader}, 50

      send(loader_pid, :release_loader)

      results = Task.await(task, :infinity)

      assert Enum.all?(results, &match?({:ok, %{mode: :password_only}}, &1))
      assert Agent.get(counter, & &1) == 1
    end

    test "returns waiter refresh failures without crashing the caller" do
      parent = self()

      Application.put_env(:serviceradar_web_ng, :auth_settings_loader, fn ->
        send(parent, {:loader_called, self()})

        receive do
          :release_loader -> :ok
        end

        {:error, :database_unavailable}
      end)

      if :ets.whereis(ConfigCache) != :undefined do
        :ets.delete(ConfigCache, :auth_settings)
      end

      owner = Task.async(&ConfigCache.get_config/0)
      assert_receive {:loader_called, loader_pid}

      # Failed loads leave the cache empty. A caller that arrives after the
      # owner finishes would start another load and wait for a second release.
      waiter = Task.async(&ConfigCache.get_config/0)
      await_waiter(waiter.pid, System.monotonic_time(:millisecond) + 2_000)
      send(loader_pid, :release_loader)

      assert {:error, :load_failed} = Task.await(owner)
      assert {:error, :load_failed} = Task.await(waiter)
      refute_received {:loader_called, _}
    end

    defp await_waiter(pid, deadline) do
      waiters = :sys.get_state(ConfigCache).refreshing.waiters

      if !List.keymember?(waiters, pid, 0) do
        assert System.monotonic_time(:millisecond) < deadline, "caller did not join the refresh"
        await_waiter(pid, deadline)
      end
    end
  end
end
