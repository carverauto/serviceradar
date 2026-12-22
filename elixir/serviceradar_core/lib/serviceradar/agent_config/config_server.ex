defmodule ServiceRadar.AgentConfig.ConfigServer do
  @moduledoc """
  GenServer that orchestrates config compilation and caching.

  Provides the main API for getting compiled configs with automatic
  caching, hash-based change detection, and cache invalidation.

  ## Usage

      # Get config for an agent
      {:ok, config} = ConfigServer.get_config(:sweep, "default", "agent-123")

      # Check if config has changed
      case ConfigServer.get_config_if_changed(:sweep, "default", nil, current_hash) do
        {:ok, config} -> # Config changed, update agent
        :unchanged -> # No change, agent is up to date
      end

      # Invalidate cache when resources change
      ConfigServer.invalidate(:sweep)
  """

  use GenServer

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentConfig.Compiler
  alias ServiceRadar.AgentConfig.ConfigCache
  alias ServiceRadar.AgentConfig.ConfigInstance
  alias ServiceRadar.AgentConfig.ConfigInvalidator
  alias ServiceRadar.AgentConfig.DependencyResolvers
  alias ServiceRadar.Edge.AgentCommandBus

  require Logger

  # Tests set this in the calling process to opt into the coalesced push
  # without flipping the application env other tests still rely on.
  @invalidation_mode_key :serviceradar_config_invalidation_mode

  # Client API

  @doc """
  Starts the ConfigServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Gets a compiled config for the specified parameters.

  Returns cached config if available, otherwise compiles and caches.
  The returned entry's `hash` reuses a non-empty compiled `config_hash`,
  prefixed with `format:` when a non-empty format is present. Configs without
  a compiled hash use `Compiler.content_hash/1` over the complete config.

  SNMP cache entries also distinguish the requested `:snmp_format` (falling
  back to `:format`, then `:legacy`) within the agent/device scope. Pass one
  format option consistently so the compiler and cache select the same format.
  """
  @spec get_config(atom(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def get_config(config_type, partition, agent_id \\ nil, opts \\ []) do
    scope = cache_scope(config_type, opts)

    # Check cache first
    case ConfigCache.get(config_type, partition, agent_id, scope) do
      {:ok, entry} ->
        {:ok, entry}

      :miss ->
        # Cache miss - compile and cache
        compile_and_cache(config_type, partition, agent_id, opts)
    end
  end

  @doc "Compiles one collector's configuration for a resolved discovery run without caching it."
  def compile_mapper_run(partition, agent_id, selection, opts) do
    opts = Keyword.put(opts, :mapper_selection, selection)

    with {:ok, compiled} <- compile(:mapper, partition, agent_id, opts) do
      {:ok, build_cache_entry(compiled)}
    end
  end

  @doc """
  Gets a compiled config only if it has changed from the given hash.

  Returns:
  - `{:ok, entry}` if config changed or not cached
  - `:unchanged` if hash matches cached config
  - `{:error, reason}` on compilation error
  """
  @spec get_config_if_changed(atom(), String.t(), String.t() | nil, String.t(), keyword()) ::
          {:ok, map()} | :unchanged | {:error, term()}
  def get_config_if_changed(config_type, partition, agent_id, current_hash, opts \\ []) do
    scope = cache_scope(config_type, opts)

    case ConfigCache.get_if_changed(config_type, partition, agent_id, current_hash, scope) do
      :unchanged ->
        :unchanged

      {:ok, entry} ->
        {:ok, entry}

      :miss ->
        # Cache miss - compile and check
        compile_cache_miss(config_type, partition, agent_id, current_hash, opts)
    end
  end

  defp compile_cache_miss(config_type, partition, agent_id, current_hash, opts) do
    case compile_and_cache(config_type, partition, agent_id, opts) do
      {:ok, entry} when entry.hash == current_hash ->
        :unchanged

      {:ok, entry} ->
        {:ok, entry}

      error ->
        error
    end
  end

  @doc """
  Drops cached configs for a config type and schedules a push.

  The cache drop is synchronous. The push is coalesced onto
  `ConfigInvalidator` and finishes after this returns. When
  `:config_invalidation_sync` is true, or the invalidator is not running,
  the push still runs in the caller before this returns.

  Scope defaults to `:all_online`. A `{:device, uid}` scope resolves the device's
  consumers in the worker; a list of agent IDs is used when pollers are already known.
  A `MapSet` of `{:device, uid}` and `{:agent, id}` entries combines both.
  """
  @spec invalidate(atom()) :: :ok
  @spec invalidate(
          atom(),
          :all_online
          | {:device, String.t()}
          | {:partition, String.t(), DependencyResolvers.agent_selection()}
          | [String.t()]
          | MapSet.t({:device | :agent, String.t()})
        ) :: :ok
  def invalidate(config_type, scope \\ :all_online)

  def invalidate(config_type, {:partition, partition, agents}) do
    ConfigCache.invalidate(config_type, partition, agents)
    AgentCommandBus.push_config_for_type(config_type, {:partition, partition, agents})
  end

  def invalidate(config_type, scope) when is_atom(config_type) do
    ConfigCache.invalidate(config_type)
    Logger.debug("ConfigServer: invalidated cache for type=#{config_type}")
    deliver_push(config_type, scope)
    :ok
  end

  defp deliver_push(config_type, scope) do
    if sync_invalidation?() or not invalidator_up?() do
      AgentCommandBus.push_config_for_type(config_type, scope)
    else
      cast_invalidation(config_type, scope)
    end
  end

  defp cast_invalidation(config_type, scope) do
    ConfigInvalidator.request(ConfigInvalidator, config_type, scope: scope)
  rescue
    ArgumentError ->
      AgentCommandBus.push_config_for_type(config_type, scope)
  catch
    :exit, _reason ->
      AgentCommandBus.push_config_for_type(config_type, scope)
  end

  defp invalidator_up? do
    is_pid(Process.whereis(ConfigInvalidator))
  end

  defp sync_invalidation? do
    case Process.get(@invalidation_mode_key) do
      :sync -> true
      :async -> false
      _ -> Application.get_env(:serviceradar_core, :config_invalidation_sync, false)
    end
  end

  @doc """
  Compiles config without using cache (force recompile).
  """
  @spec compile(atom(), String.t(), String.t() | nil, keyword()) ::
          {:ok, map() | ConfigInstance.t()} | {:error, term()}
  def compile(config_type, partition, agent_id, opts \\ []) do
    case Compiler.compiler_for(config_type) do
      {:ok, compiler} ->
        compiler.compile(partition, agent_id, opts)

      {:error, :unknown_config_type} ->
        # No compiler registered - try to load from database
        load_from_database(config_type, partition, agent_id)
    end
  end

  # GenServer callbacks

  @impl true
  def init(_opts) do
    {:ok, %{}}
  end

  # Private helpers

  defp compile_and_cache(config_type, partition, agent_id, opts) do
    scope = cache_scope(config_type, opts)

    case compile(config_type, partition, agent_id, opts) do
      {:ok, compiled_result} ->
        entry = build_cache_entry(compiled_result)
        ConfigCache.put(config_type, partition, agent_id, entry, scope)
        {:ok, entry}

      {:error, _} = error ->
        error
    end
  end

  defp build_cache_entry(%ConfigInstance{compiled_config: compiled_config} = instance) do
    %{
      config: compiled_config,
      hash: instance.content_hash || Compiler.content_hash(compiled_config),
      version: instance.version || 1,
      config_instance_id: instance.id,
      cached_at: DateTime.utc_now()
    }
  end

  defp build_cache_entry(compiled_config) do
    %{
      config: compiled_config,
      hash: compiled_config_hash(compiled_config),
      version: 1,
      cached_at: DateTime.utc_now()
    }
  end

  defp compiled_config_hash(%{"config_hash" => hash} = compiled_config)
       when is_binary(hash) and hash != "" do
    case Map.get(compiled_config, "format") do
      format when is_binary(format) and format != "" -> "#{format}:#{hash}"
      _ -> hash
    end
  end

  defp compiled_config_hash(compiled_config) do
    Compiler.content_hash(compiled_config)
  end

  defp load_from_database(config_type, partition, agent_id) do
    # DB connection's search_path determines the schema
    actor = SystemActor.system(:config_server)

    # Try to load pre-compiled config from database using the :for_agent read action
    query =
      Ash.Query.for_read(ConfigInstance, :for_agent, %{
        config_type: config_type,
        partition: partition,
        agent_id: agent_id
      })

    case Ash.read(query, actor: actor) do
      {:ok, [instance | _]} ->
        {:ok, instance}

      {:ok, []} ->
        {:error, :no_config_found}

      {:error, reason} ->
        Logger.warning("ConfigServer: failed to load config from database: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("ConfigServer: exception loading config: #{inspect(e)}")
      {:error, e}
  end

  defp cache_scope(config_type, opts)

  # SNMP config output depends on agent_id (per-agent profile targeting via
  # SNMPProfile.agent_ids), so the cache scope MUST include the agent_id to
  # avoid two agents sharing a device_uid (or both nil) bleeding each other's
  # gated config. Other per-device compilers key on device_uid only.
  defp cache_scope(:snmp, opts) do
    device_uid =
      case Keyword.get(opts, :device_uid) do
        device_uid when is_binary(device_uid) and device_uid != "" -> device_uid
        _ -> nil
      end

    base_scope =
      case Keyword.get(opts, :agent_id) do
        agent_id when is_binary(agent_id) and agent_id != "" -> {:agent, agent_id, device_uid}
        _ -> device_uid && {:device_uid, device_uid}
      end

    case Keyword.get(opts, :snmp_format, Keyword.get(opts, :format, :legacy)) do
      :legacy -> base_scope
      format -> {:snmp_format, format, base_scope}
    end
  end

  # Sweep output bytes depend on the wire format selected for the agent, so
  # the shared-targets format must not share the legacy cache entry: without
  # a format scope an agent whose capabilities change would be served the
  # other format's document until the next invalidation. Legacy keeps the
  # historical unscoped entry, so existing cache readers and warmed entries
  # are unaffected.
  defp cache_scope(:sweep, opts) do
    case Keyword.get(opts, :sweep_format, :legacy) do
      :legacy -> nil
      format -> {:sweep_format, format}
    end
  end

  defp cache_scope(:netperf, opts) do
    case Keyword.get(opts, :agent_id) do
      agent_id when is_binary(agent_id) and agent_id != "" -> {:agent, agent_id}
      _ -> nil
    end
  end

  defp cache_scope(config_type, opts) when config_type in [:mapper, :sysmon, :visibility] do
    case Keyword.get(opts, :device_uid) do
      device_uid when is_binary(device_uid) and device_uid != "" ->
        {:device_uid, device_uid}

      _ ->
        nil
    end
  end

  defp cache_scope(_config_type, _opts), do: nil
end
