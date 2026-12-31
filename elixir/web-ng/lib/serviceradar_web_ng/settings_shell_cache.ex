defmodule ServiceRadarWebNG.SettingsShellCache do
  @moduledoc """
  Lightweight ETS TTL cache for Settings shell status cards and pending-approval
  badge counts.

  Initialized by `ServiceRadarWebNG.Application` so the named ETS table lives
  for the lifetime of the OTP application while `Settings.StatusCards` and
  `Settings.PendingApprovals` share short-lived (default 30s) cached aggregates
  across Settings navigations without hitting CNPG on every click.

  Configured via `config :serviceradar_web_ng, :settings_shell_cache_ttl_ms`.
  Setting the TTL to `0` (the default in `config/test.exs`) disables reads and
  writes so tests never see cross-test cache state.
  """

  @table :serviceradar_settings_shell_cache
  @default_ttl_ms 30_000
  @max_entries 64

  @doc "Initializes the shared ETS cache table for Settings shell data."
  @spec init() :: :ok
  def init do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
        :ok

      _tid ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Removes all cached Settings shell entries on this node."
  @spec clear() :: :ok
  def clear do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _tid -> :ets.delete_all_objects(@table)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Returns the configured cache TTL in milliseconds."
  @spec ttl_ms() :: non_neg_integer()
  def ttl_ms do
    case Application.get_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, @default_ttl_ms) do
      ttl when is_integer(ttl) and ttl >= 0 -> ttl
      _ -> @default_ttl_ms
    end
  end

  @doc "Looks up a cached entry if present and unexpired at `now_ms`."
  @spec get(term(), integer()) :: {:ok, term()} | :miss
  def get(key, now_ms \\ System.monotonic_time(:millisecond)) do
    case :ets.whereis(@table) do
      :undefined ->
        :miss

      _tid ->
        case :ets.lookup(@table, key) do
          [{^key, value, expires_at_ms}] when now_ms < expires_at_ms -> {:ok, value}
          _ -> :miss
        end
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Stores a cached entry until `expires_at_ms`, clearing if bounded size is reached."
  @spec put(term(), term(), integer()) :: :ok
  def put(key, value, expires_at_ms) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      _tid ->
        if :ets.info(@table, :size) >= @max_entries do
          :ets.delete_all_objects(@table)
        end

        :ets.insert(@table, {key, value, expires_at_ms})
        :ok
    end
  rescue
    ArgumentError -> :ok
  end
end
