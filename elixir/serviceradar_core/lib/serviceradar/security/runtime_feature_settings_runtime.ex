defmodule ServiceRadar.Security.RuntimeFeatureSettingsRuntime do
  @moduledoc """
  Cluster-wide ETS cache for `ServiceRadar.Security.RuntimeFeatureSettings`.

  Owns the public ETS table `:serviceradar_runtime_feature_settings`
  (`read_concurrency: true`). Loads explicit DB overrides at boot (when the
  repository is enabled), subscribes to `ServiceRadar.PubSub` topic
  `"runtime_feature_settings:changed"`, and monitors `:nodeup` events so nodes
  recover any broadcasts missed during partitions.

  Hot-path reads (`enabled?/1`, `value/1`) perform only a single ETS lookup with
  zero database queries and fall soft to
  `ServiceRadar.Security.RuntimeFeatureSettings.bootstrap_default/1` when a DB
  override is `NULL` or the table is unavailable (early boot / DB-free tests).
  """

  use GenServer

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Observability.GeoIP
  alias ServiceRadar.Security.RuntimeFeatureSettings
  alias ServiceRadar.Security.RuntimeFeatureSettings.Notifier

  require Logger

  @table :serviceradar_runtime_feature_settings
  @overrides_key :overrides
  @meta_key :meta

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns the effective enabled state for `key`:
  `availability(key).available and value(key)`.
  """
  @spec enabled?(atom()) :: boolean()
  def enabled?(key) when is_atom(key) do
    describe(key).effective_enabled
  end

  @doc """
  Returns the configured boolean value for `key` (explicit DB override when set,
  otherwise the deployment's bootstrap default), without applying infrastructure
  availability checks.
  """
  @spec value(atom()) :: boolean()
  def value(key) when is_atom(key) do
    case db_override(key) do
      value when is_boolean(value) -> value
      nil -> RuntimeFeatureSettings.bootstrap_default(key)
    end
  end

  @doc """
  Returns the full structured description for a single toggle key.
  """
  @spec describe(atom()) :: map()
  def describe(key) when is_atom(key) do
    meta = RuntimeFeatureSettings.metadata(key) || %{}

    resolved =
      RuntimeFeatureSettings.resolve(
        db_override(key),
        RuntimeFeatureSettings.bootstrap_default(key),
        RuntimeFeatureSettings.availability(key)
      )

    Map.merge(resolved, %{
      key: Atom.to_string(key),
      group: meta |> Map.get(:group) |> atom_to_string_or_nil(),
      label: Map.get(meta, :label),
      description: Map.get(meta, :description),
      requires_permission: Map.get(meta, :permission)
    })
  end

  @doc """
  Returns all toggle descriptions for `group`.
  """
  @spec describe_group(atom()) :: [map()]
  def describe_group(group) when is_atom(group) do
    group
    |> RuntimeFeatureSettings.group_keys()
    |> Enum.map(&describe/1)
  end

  @doc """
  Returns a map of `%{group => [toggle_description]}` for all toggle groups.
  """
  @spec snapshot() :: %{optional(atom()) => [map()]}
  def snapshot do
    Map.new(RuntimeFeatureSettings.groups(), fn group ->
      {group, describe_group(group)}
    end)
  end

  @doc """
  Returns the cached singleton metadata (`%{revision: integer() | nil, updated_at: DateTime.t() | nil}`).
  """
  @spec meta() :: %{revision: integer() | nil, updated_at: DateTime.t() | nil}
  def meta do
    case safe_lookup(@meta_key) do
      [{@meta_key, meta}] when is_map(meta) -> meta
      _ -> %{revision: nil, updated_at: nil}
    end
  end

  @doc """
  Synchronously reloads the singleton overrides from CNPG into ETS.
  """
  @spec refresh() :: :ok | {:error, term()}
  def refresh do
    if is_pid(Process.whereis(__MODULE__)) do
      GenServer.call(__MODULE__, :refresh)
    else
      load_from_db()
    end
  end

  @doc """
  Writes a freshly committed `RuntimeFeatureSettings` record straight into ETS
  for immediate read-your-writes consistency on the writing node before the
  PubSub broadcast arrives.
  """
  @spec put_record(struct() | map() | nil) :: :ok
  def put_record(record) do
    previous_geoip_city = value(:geolite_city_enabled)
    overrides = RuntimeFeatureSettings.overrides_from_record(record)
    meta = meta_from_record(record)
    safe_insert({@overrides_key, overrides})
    safe_insert({@meta_key, meta})

    if value(:geolite_city_enabled) != previous_geoip_city do
      sync_geoip_city()
    end

    :ok
  end

  @doc "ETS table name owned by this GenServer."
  @spec table() :: atom()
  def table, do: @table

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    ensure_table()

    if pubsub_available?() do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, Notifier.topic())
    end

    if Node.alive?() do
      :net_kernel.monitor_nodes(true)
    end

    {:ok, %{}, {:continue, :initial_load}}
  end

  @impl true
  def handle_continue(:initial_load, state) do
    if repo_available?() do
      _ = load_from_db()
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:refresh, _from, state) do
    result = load_from_db()
    {:reply, result, state}
  end

  @impl true
  def handle_info({:runtime_feature_settings_updated, _payload}, state) do
    if repo_available?() do
      _ = load_from_db()
    end

    {:noreply, state}
  end

  def handle_info({:nodeup, _node}, state) do
    if repo_available?() do
      _ = load_from_db()
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Private Helpers ---

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

      _tid ->
        @table
    end
  end

  defp db_override(key) do
    case safe_lookup(@overrides_key) do
      [{@overrides_key, overrides}] when is_map(overrides) ->
        case Map.get(overrides, key) do
          value when is_boolean(value) -> value
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp load_from_db do
    if repo_available?() do
      actor = SystemActor.system(:runtime_feature_settings_runtime)

      case RuntimeFeatureSettings
           |> Ash.Query.for_read(:get_singleton, %{}, actor: actor)
           |> Ash.read_one(actor: actor) do
        {:ok, record} ->
          put_record(record)
          :ok

        {:error, reason} ->
          Logger.debug("RuntimeFeatureSettingsRuntime refresh failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      :ok
    end
  rescue
    error ->
      Logger.debug("RuntimeFeatureSettingsRuntime refresh error: #{Exception.message(error)}")
      {:error, error}
  end

  defp meta_from_record(nil), do: %{revision: nil, updated_at: nil}

  defp meta_from_record(record) when is_map(record) do
    %{
      revision: Map.get(record, :revision),
      updated_at: Map.get(record, :updated_at)
    }
  end

  defp repo_available? do
    Application.get_env(:serviceradar_core, :repo_enabled, true) == true and
      is_pid(Process.whereis(ServiceRadar.Repo))
  end

  defp pubsub_available? do
    is_pid(Process.whereis(ServiceRadar.PubSub))
  end

  defp sync_geoip_city do
    GeoIP.sync_city_database()
  rescue
    error ->
      Logger.debug("RuntimeFeatureSettingsRuntime GeoIP sync error: #{Exception.message(error)}")
      :ok
  end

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

  defp atom_to_string_or_nil(nil), do: nil
  defp atom_to_string_or_nil(atom) when is_atom(atom), do: Atom.to_string(atom)
end
