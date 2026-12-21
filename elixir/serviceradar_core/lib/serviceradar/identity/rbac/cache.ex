defmodule ServiceRadar.Identity.RBAC.Cache do
  @moduledoc """
  ETS-based cross-process authorization cache for RBAC.

  Provides a shared cache keyed by user_id, storing each user's
  `ServiceRadar.Identity.RBAC.AuthorizationContext` (permission MapSet plus
  granted device group ids) with configurable TTL. All BEAM processes in the VM
  share this cache, eliminating redundant DB queries for the same user.

  Keys carry a namespace (`@namespace`) that changes whenever the shape of the
  cached value does, so an entry written in an older shape is never returned.

  Every invalidation advances a generation (one per user, plus one for
  `invalidate_all/0`) before deleting. A loader reads `generation/1` before it
  queries and passes it to `put/3`; an entry is only returned while the
  generation it was loaded under is still current, so a load that an
  invalidation overtook can never be served from the cache.

  This ETS table is the only resolver cache. Every BEAM process observes the
  same TTL-bound entries and invalidation broadcasts; there is no process-local
  permission cache.
  """
  use GenServer

  alias ServiceRadar.Identity.RBAC.AuthorizationContext

  @table :rbac_permissions_cache
  @namespace :authorization_context_v1
  @cleanup_interval to_timeout(minute: 1)
  @default_ttl_seconds 300

  # --- Public API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Fetch a user's cached authorization context.
  Returns `{:ok, AuthorizationContext.t()}` or `:miss`.
  """
  @spec get(String.t()) :: {:ok, AuthorizationContext.t()} | :miss
  def get(user_id) when is_binary(user_id) do
    key = key(user_id)

    case safe_lookup(key) do
      [{^key, %AuthorizationContext{} = context, expiry, loaded_under}] ->
        cond do
          System.monotonic_time(:second) >= expiry ->
            safe_delete(key)
            :miss

          loaded_under != generation(user_id) ->
            :miss

          true ->
            {:ok, context}
        end

      _ ->
        :miss
    end
  end

  def get(_), do: :miss

  @typedoc "Opaque: the invalidation generation a load started under."
  @type generation :: {non_neg_integer(), non_neg_integer()}

  @doc "The user's current invalidation generation; read it before loading."
  @spec generation(String.t() | nil) :: generation()
  def generation(user_id) when is_binary(user_id) do
    {counter({:generation, :all}), counter({:generation, user_id})}
  end

  def generation(_user_id), do: {counter({:generation, :all}), 0}

  @doc "Store a context loaded under the user's current generation."
  @spec put(String.t(), AuthorizationContext.t()) :: :ok
  def put(user_id, context) when is_binary(user_id),
    do: put(user_id, context, generation(user_id))

  def put(_, _), do: :ok

  @doc """
  Store a context loaded under `generation`. If the user was invalidated since,
  the entry is never returned.
  """
  @spec put(String.t(), AuthorizationContext.t(), generation()) :: :ok
  def put(user_id, %AuthorizationContext{} = context, generation) when is_binary(user_id) do
    expiry = System.monotonic_time(:second) + ttl_seconds()
    safe_insert({key(user_id), context, expiry, generation})
    :ok
  end

  def put(_, _, _), do: :ok

  @doc "Remove a specific user's cached authorization context."
  @spec invalidate(String.t()) :: :ok
  def invalidate(user_id) when is_binary(user_id) do
    advance({:generation, user_id})
    safe_delete(key(user_id))
    :ok
  end

  def invalidate(_), do: :ok

  @doc "Clear the entire permission cache."
  @spec invalidate_all() :: :ok
  def invalidate_all do
    advance({:generation, :all})
    safe_delete_all()
    :ok
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(opts) do
    table_opts = [:set, :public, :named_table, read_concurrency: true]
    @table = :ets.new(@table, table_opts)

    # Subscribe to RBAC invalidation events
    if pubsub_available?() do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, "rbac:cache_invalidation")
    end

    schedule_cleanup()

    {:ok, %{ttl_seconds: Keyword.get(opts, :ttl_seconds, config_ttl())}}
  end

  @impl true
  def handle_info(:cleanup_expired, state) do
    now = System.monotonic_time(:second)

    :ets.foldl(
      fn
        {key, _context, expiry, _generation}, acc ->
          if now >= expiry, do: :ets.delete(@table, key)
          acc

        _generation_counter, acc ->
          acc
      end,
      :ok,
      @table
    )

    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info({:rbac_cache_invalidate, user_id}, state) do
    invalidate(user_id)
    {:noreply, state}
  end

  def handle_info({:rbac_cache_invalidate_all}, state) do
    invalidate_all()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private Helpers ---

  defp key(user_id), do: {@namespace, user_id}

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup_expired, @cleanup_interval)
  end

  defp ttl_seconds do
    config_ttl()
  end

  defp config_ttl do
    :serviceradar_core
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:ttl_seconds, @default_ttl_seconds)
  end

  defp pubsub_available? do
    case Process.whereis(ServiceRadar.PubSub) do
      pid when is_pid(pid) -> true
      _ -> false
    end
  end

  # Safe ETS operations that handle table-not-yet-created scenarios
  defp safe_lookup(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end

  defp safe_insert(entry) do
    :ets.insert(@table, entry)
  rescue
    ArgumentError -> :ok
  end

  defp counter(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  defp advance(key) do
    :ets.update_counter(@table, key, 1, {key, 0})
  rescue
    ArgumentError -> 0
  end

  defp safe_delete(key) do
    :ets.delete(@table, key)
  rescue
    ArgumentError -> :ok
  end

  defp safe_delete_all do
    :ets.match_delete(@table, {{@namespace, :_}, :_, :_, :_})
  rescue
    ArgumentError -> :ok
  end
end
