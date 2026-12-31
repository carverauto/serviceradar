defmodule ServiceRadarWebNGWeb.Auth.ConfigCache do
  @moduledoc """
  Caches authentication settings for fast access during request handling.

  This GenServer maintains an ETS cache of the auth_settings configuration,
  refreshing it on a TTL basis and responding to PubSub invalidation events
  when an admin updates the configuration.

  ## Usage

      # Get current auth settings (cached)
      {:ok, settings} = ConfigCache.get_config()

      # Force a refresh (rarely needed)
      ConfigCache.refresh()

  ## Cache Behavior

  - TTL: 60 seconds (configurable)
  - Immediate invalidation via PubSub when admin saves changes
  - Fallback to database on cache miss
  - Returns `{:error, :not_configured}` if no settings exist

  When new settings no longer let every account sign in with its password, the
  open pages, channels and streams on this node are asked again whether their
  sign-in may go on. This happens here because only now do the new settings decide.
  """

  use GenServer

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.AuthSettings
  alias ServiceRadarWebNG.Auth.UserSockets
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy

  require Logger

  @table __MODULE__
  @default_ttl_ms 60_000
  @refresh_timeout 15_000
  @pubsub_topic "auth_settings:changed"
  @pubsub_server ServiceRadar.PubSub

  # Client API

  @doc """
  Starts the ConfigCache GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Gets the cached auth settings.

  Returns `{:ok, settings}` if configured, `{:error, :not_configured}` otherwise.
  The result is cached and will be refreshed after the TTL expires or when
  the settings are updated via the admin UI.
  """
  def get_config do
    case cached_auth_settings() do
      {:ok, settings} -> {:ok, settings}
      {:error, :not_configured} = error -> error
      :stale -> coordinated_refresh(:stale)
      :miss -> coordinated_refresh(:miss)
    end
  end

  @doc """
  Gets the cached auth settings, raising on error.

  Raises `RuntimeError` if settings are not configured.
  """
  def get_config! do
    case get_config() do
      {:ok, settings} -> settings
      {:error, reason} -> raise "Failed to get auth config: #{inspect(reason)}"
    end
  end

  @doc """
  Forces a cache refresh.

  Useful after manual database changes outside of the normal update flow.
  """
  def refresh do
    coordinated_refresh(:force)
  end

  @doc """
  Forces a refresh, like `refresh/0`.

  Call this after updating auth settings to ensure all nodes pick up changes.
  The settings cached before are compared with the new ones, and are not served
  again when the refresh fails.
  """
  def invalidate, do: refresh()

  @doc """
  Checks if SSO is enabled without fetching full settings.

  This is a fast path for checking if SSO redirection should happen.
  """
  def sso_enabled? do
    case get_config() do
      {:ok, settings} -> AuthSettings.sso_enabled?(settings)
      {:error, _} -> false
    end
  end

  @doc """
  Gets the current authentication mode.

  Returns `:password_only`, `:active_sso`, or `:passive_proxy`.
  """
  def get_mode do
    case get_config() do
      {:ok, settings} -> settings.mode
      {:error, _} -> :password_only
    end
  end

  @doc """
  Whether an upstream gateway authenticates users on this deployment.

  In this mode a bearer token on a request belongs to the gateway, so
  ServiceRadar's own access tokens are not accepted.

  Settings that were never saved mean normal sign-in. When they could not be
  read, the answer is unknown and the error is returned.
  """
  @spec fetch_passive_proxy() :: {:ok, boolean()} | {:error, term()}
  def fetch_passive_proxy do
    case get_config() do
      {:ok, settings} -> {:ok, match?(%{is_enabled: true, mode: :passive_proxy}, settings)}
      {:error, :not_configured} -> {:ok, false}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Like `fetch_passive_proxy/0`, but false when the settings could not be read."
  @spec passive_proxy?() :: boolean()
  def passive_proxy?, do: fetch_passive_proxy() == {:ok, true}

  @doc """
  Alias for get_config/0 for consistency with other code.
  """
  def get_settings do
    get_config()
  end

  @doc """
  Gets a cached value by key.

  Returns `{:ok, value}` if found and not expired, `:miss` otherwise.
  Used for caching OIDC discovery metadata, JWKS, etc.

  Options:
  - `:now` - Monotonic millisecond the expiry is judged at (default: now)
  """
  def get_cached(key, opts \\ []) do
    case :ets.lookup(@table, {:cache, key}) do
      [{{:cache, ^key}, value, expires_at}] ->
        if monotonic_now(opts) < expires_at do
          {:ok, value}
        else
          :ets.delete(@table, {:cache, key})
          :miss
        end

      [] ->
        :miss
    end
  end

  @doc """
  Stores a value in the cache with optional TTL.

  Options:
  - `:ttl` - Time-to-live in milliseconds (default: 60 seconds)
  - `:now` - Monotonic millisecond the TTL starts at (default: now)
  """
  def put_cached(key, value, opts \\ []) do
    ttl = Keyword.get(opts, :ttl, @default_ttl_ms)
    expires_at = monotonic_now(opts) + ttl
    :ets.insert(@table, {{:cache, key}, value, expires_at})
    :ok
  end

  defp monotonic_now(opts), do: Keyword.get_lazy(opts, :now, fn -> System.monotonic_time(:millisecond) end)

  @doc """
  Removes a cached value by key.
  """
  def delete_cached(key) do
    :ets.delete(@table, {:cache, key})
    :ok
  end

  @doc """
  Clears all cached values (but not auth_settings).
  """
  def clear_cache do
    :ets.match_delete(@table, {{:cache, :_}, :_, :_})
    :ok
  end

  # Server Callbacks

  @impl GenServer
  def init(opts) do
    # Create ETS table for caching
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])

    # Subscribe to auth settings changes
    Phoenix.PubSub.subscribe(@pubsub_server, @pubsub_topic)

    ttl_ms = Keyword.get(opts, :ttl_ms, @default_ttl_ms)

    # Store TTL in ETS so refreshes can happen in the caller process without a GenServer call.
    :ets.insert(@table, {:ttl_ms, ttl_ms})

    {:ok, %{ttl_ms: ttl_ms, refreshing: nil}}
  end

  @impl GenServer
  def handle_call({:begin_refresh, mode}, from, state) do
    reply_or_wait_for_refresh(mode, from, state)
  end

  def handle_call({:complete_refresh, refresh_ref, result}, _from, state) do
    case state.refreshing do
      %{ref: ^refresh_ref, waiters: waiters, monitor_ref: monitor_ref} ->
        Process.demonitor(monitor_ref, [:flush])
        previous = last_settings(:none)
        cache_refresh_result(result, state.ttl_ms)
        recheck_sockets(previous, last_settings(:none))
        Enum.each(waiters, &GenServer.reply(&1, result))
        {:reply, result, %{state | refreshing: nil}}

      _ ->
        effective_refresh_result(result, state)
    end
  end

  @impl GenServer
  def handle_info({:auth_settings_updated, settings}, state) do
    Logger.info("Auth settings updated, refreshing cache")
    # What an administrator changed is unknown when nothing was cached.
    previous = last_settings(%{mode: :password_only, passkeys_enabled: true})
    cache_settings(settings, state.ttl_ms)
    recheck_sockets(previous, settings)

    case state.refreshing do
      %{waiters: waiters, monitor_ref: monitor_ref} ->
        Process.demonitor(monitor_ref, [:flush])
        Enum.each(waiters, &GenServer.reply(&1, {:ok, settings}))
        {:noreply, %{state | refreshing: nil}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor_ref, :process, _pid, reason}, state) do
    case state.refreshing do
      %{monitor_ref: ^monitor_ref, waiters: waiters} ->
        Logger.warning("Auth config refresh owner exited before completion: #{inspect(reason)}")
        Enum.each(waiters, &GenServer.reply(&1, {:error, :load_failed}))
        {:noreply, %{state | refreshing: nil}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # Private Functions

  defp coordinated_refresh(mode) do
    case GenServer.call(__MODULE__, {:begin_refresh, mode}, @refresh_timeout) do
      {:ok, _settings} = ok ->
        ok

      {:error, _reason} = error ->
        error

      {:refresh, refresh_ref, _ttl_ms} ->
        result = load_settings_result()

        GenServer.call(
          __MODULE__,
          {:complete_refresh, refresh_ref, result},
          @refresh_timeout
        )
    end
  end

  defp reply_or_wait_for_refresh(mode, from, state) do
    case {mode, cached_auth_settings(), state.refreshing} do
      {:force, _cached, %{waiters: waiters} = refreshing} ->
        {:noreply, %{state | refreshing: %{refreshing | waiters: [from | waiters]}}}

      {:force, _cached, nil} ->
        {new_state, refresh_ref} = begin_refresh(state, from)
        {:reply, {:refresh, refresh_ref, state.ttl_ms}, new_state}

      {_mode, {:ok, settings}, _refreshing} ->
        {:reply, {:ok, settings}, state}

      {_mode, {:error, :not_configured} = error, _refreshing} ->
        {:reply, error, state}

      {_mode, _cached, %{waiters: waiters} = refreshing} ->
        {:noreply, %{state | refreshing: %{refreshing | waiters: [from | waiters]}}}

      {_mode, _cached, nil} ->
        {new_state, refresh_ref} = begin_refresh(state, from)
        {:reply, {:refresh, refresh_ref, state.ttl_ms}, new_state}
    end
  end

  defp begin_refresh(state, {owner, _tag}) do
    refresh_ref = make_ref()
    monitor_ref = Process.monitor(owner)

    new_state = %{state | refreshing: %{ref: refresh_ref, monitor_ref: monitor_ref, waiters: []}}
    {new_state, refresh_ref}
  end

  defp load_settings_result do
    case load_settings() do
      {:ok, settings} ->
        {:ok, settings}

      {:error, :not_configured} ->
        Logger.debug("Auth settings are not configured; using password-only defaults")
        {:error, :not_configured}

      {:error, error} ->
        Logger.error("Failed to load auth_settings: #{inspect(error)}")
        {:error, :load_failed}
    end
  catch
    # Report it like any other failed read, so that the refresh completes for
    # everybody waiting for it.
    kind, reason ->
      Logger.error("Failed to load auth_settings: #{Exception.format_banner(kind, reason, __STACKTRACE__)}")
      {:error, :load_failed}
  end

  defp cache_refresh_result({:ok, settings}, ttl_ms), do: cache_settings(settings, ttl_ms)

  defp cache_refresh_result({:error, :not_configured}, ttl_ms), do: cache_not_configured(ttl_ms)

  defp cache_refresh_result({:error, _reason}, _ttl_ms),
    do: :ets.update_element(@table, :auth_settings, {3, System.monotonic_time(:millisecond)})

  defp effective_refresh_result(result, state) do
    case cached_auth_settings() do
      {:ok, _settings} = cached -> {:reply, cached, state}
      {:error, :not_configured} = cached -> {:reply, cached, state}
      _miss_or_stale -> {:reply, result, state}
    end
  end

  defp load_settings do
    auth_settings_loader().()
  end

  defp auth_settings_loader do
    Application.get_env(:serviceradar_web_ng, :auth_settings_loader, &load_settings_from_db/0)
  end

  defp load_settings_from_db do
    actor = SystemActor.system(:config_cache)

    case Ash.read_one(AuthSettings, actor: actor) do
      {:ok, nil} -> {:error, :not_configured}
      {:ok, settings} -> {:ok, settings}
      {:error, error} -> {:error, error}
    end
  end

  defp cache_settings(settings, ttl_ms) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    :ets.insert(@table, {:auth_settings, settings, expires_at})
  end

  defp cache_not_configured(ttl_ms) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    :ets.insert(@table, {:auth_settings, :not_configured, expires_at})
  end

  # The settings cached last, however old they are.
  defp last_settings(default) do
    case :ets.lookup(@table, :auth_settings) do
      [{:auth_settings, settings, _expires_at}] -> settings
      [] -> default
    end
  end

  defp recheck_sockets(previous, settings) do
    if (password_only?(previous) and not password_only?(settings)) or
         (passkeys_enabled?(previous) and not passkeys_enabled?(settings)),
       do: UserSockets.recheck_node(),
       else: :ok
  end

  defp password_only?(:not_configured), do: true
  defp password_only?(settings), do: LoginPolicy.password_only?(settings)

  defp passkeys_enabled?(%{passkeys_enabled: true}), do: true
  defp passkeys_enabled?(_settings), do: false

  defp cached_auth_settings do
    case :ets.lookup(@table, :auth_settings) do
      [{:auth_settings, value, expires_at}] ->
        if System.monotonic_time(:millisecond) < expires_at do
          case value do
            :not_configured -> {:error, :not_configured}
            settings -> {:ok, settings}
          end
        else
          :stale
        end

      [] ->
        :miss
    end
  end
end
