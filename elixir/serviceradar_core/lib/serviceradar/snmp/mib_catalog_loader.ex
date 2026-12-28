defmodule ServiceRadar.SNMP.MibCatalogLoader do
  @moduledoc """
  Per-node supervised loader for the read-only SNMP MIB hot catalog NIF.

  Holds the shipped catalog and the operator layer catalog as immutable
  `ServiceRadar.SNMP.MibCatalogNif` resources, plus operator notification
  severity overrides. Lookups check the operator layer first, then the shipped
  catalog, via a lock-free `:persistent_term` snapshot.

  Reloads asynchronously on PubSub broadcasts to `"snmp:mibs:catalog"`.
  """

  use GenServer

  alias ServiceRadar.SNMP.MibCatalogNif
  alias ServiceRadar.SNMP.Mibs.MibSeverityOverride

  require Logger

  @pubsub_topic "snmp:mibs:catalog"
  @snapshot_key {__MODULE__, :snapshot}
  @default_shipped_catalog_path "/usr/share/serviceradar/mibs/catalog.bin"

  @type layer_handle :: %{
          ref: reference(),
          sha256: String.t(),
          entry_count: non_neg_integer(),
          byte_len: non_neg_integer(),
          loaded_at: DateTime.t()
        }

  @type snapshot :: %{
          shipped: layer_handle() | nil,
          operator: layer_handle() | nil,
          severity_overrides: %{String.t() => String.t()},
          loaded_at: DateTime.t() | nil,
          last_error: String.t() | nil
        }

  @empty_snapshot %{
    shipped: nil,
    operator: nil,
    severity_overrides: %{},
    loaded_at: nil,
    last_error: nil
  }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "PubSub topic for MIB catalog and severity override invalidation broadcasts."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  @doc "Broadcasts a catalog reload notification to all nodes."
  @spec broadcast_reload(map()) :: :ok | {:error, term()}
  def broadcast_reload(metadata \\ %{}) when is_map(metadata) do
    if pubsub_available?() do
      Phoenix.PubSub.broadcast(
        ServiceRadar.PubSub,
        @pubsub_topic,
        {:snmp_mib_catalog_changed, metadata}
      )
    else
      :ok
    end
  end

  @doc "Synchronously reloads shipped/operator catalogs and severity overrides."
  @spec reload(GenServer.server()) :: :ok | {:error, term()}
  def reload(server \\ __MODULE__) do
    GenServer.call(server, :reload, to_timeout(minute: 1))
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Returns the current catalog snapshot status."
  @spec status(GenServer.server()) :: snapshot() | {:error, term()}
  def status(server \\ __MODULE__) do
    if server == __MODULE__ do
      snapshot()
    else
      GenServer.call(server, :status)
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Returns the shipped and operator catalog SHA-256 digests."
  @spec digests(snapshot()) :: %{shipped: String.t() | nil, operator: String.t() | nil}
  def digests(snap \\ snapshot()) do
    %{
      shipped: get_in(snap, [:shipped, :sha256]),
      operator: get_in(snap, [:operator, :sha256])
    }
  end

  @doc """
  Looks up an OID string in the active catalogs (operator layer first, then shipped).
  Applies operator severity overrides when present.
  """
  @spec lookup_oid(String.t(), keyword()) :: {:ok, map() | nil} | {:error, String.t()}
  def lookup_oid(oid, opts \\ []) when is_binary(oid) do
    snap = Keyword.get(opts, :snapshot, snapshot())
    nif = Keyword.get(opts, :nif_module, MibCatalogNif)

    with {:ok, result} <- lookup_layers(snap, nif, oid) do
      {:ok, apply_severity_override(result, oid, snap.severity_overrides)}
    end
  end

  @doc """
  Resolves notification severity: operator override, then entry severity, else `"informational"`.
  """
  @spec severity_for(String.t(), map() | nil, keyword()) :: String.t()
  def severity_for(oid, entry \\ nil, opts \\ []) when is_binary(oid) do
    snap = Keyword.get(opts, :snapshot, snapshot())
    normalized = normalize_oid(oid)

    Map.get(snap.severity_overrides, normalized) ||
      Map.get(snap.severity_overrides, oid) ||
      (is_map(entry) && (entry[:severity] || entry["severity"])) ||
      "informational"
  end

  @doc "Reads the current lock-free snapshot from persistent_term."
  @spec snapshot() :: snapshot()
  def snapshot do
    :persistent_term.get(@snapshot_key, @empty_snapshot)
  end

  @doc false
  def put_snapshot_for_test(snap) when is_map(snap) do
    :persistent_term.put(@snapshot_key, Map.merge(@empty_snapshot, snap))
  end

  @doc false
  def clear_snapshot_for_test do
    :persistent_term.erase(@snapshot_key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Computes lowercase SHA-256 hex digest of a binary."
  @spec sha256_hex(binary()) :: String.t()
  def sha256_hex(bytes) when is_binary(bytes) do
    :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
  end

  # --- GenServer callbacks ---------------------------------------------------

  @impl true
  def init(opts) do
    subscribe? = Keyword.get(opts, :subscribe?, true)

    if subscribe? and pubsub_available?() do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, @pubsub_topic)
    end

    state = %{
      name: Keyword.get(opts, :name, __MODULE__),
      nif_module: Keyword.get(opts, :nif_module, MibCatalogNif),
      shipped_loader: Keyword.get(opts, :shipped_loader, &default_shipped_loader/0),
      operator_loader: Keyword.get(opts, :operator_loader, &default_operator_loader/0),
      overrides_loader: Keyword.get(opts, :overrides_loader, &default_overrides_loader/0),
      snapshot: @empty_snapshot
    }

    if Keyword.get(opts, :load_on_init, true) do
      {:ok, state, {:continue, :initial_load}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:initial_load, state) do
    {new_state, _reply} = perform_reload(state)
    {:noreply, new_state}
  end

  @impl true
  def handle_call(:reload, _from, state) do
    {new_state, reply} = perform_reload(state)
    {:reply, reply, new_state}
  end

  def handle_call(:status, _from, state) do
    {:reply, state.snapshot, state}
  end

  @impl true
  def handle_info({:snmp_mib_catalog_changed, _meta}, state) do
    {new_state, _reply} = perform_reload(state)
    {:noreply, new_state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # --- Internal --------------------------------------------------------------

  defp perform_reload(state) do
    shipped_result = load_layer(state.shipped_loader, state.nif_module, state.snapshot.shipped)
    operator_result = load_layer(state.operator_loader, state.nif_module, state.snapshot.operator)
    overrides_result = load_overrides(state.overrides_loader, state.snapshot.severity_overrides)

    errors =
      Enum.reject(
        [
          error_entry("shipped", shipped_result),
          error_entry("operator", operator_result),
          error_entry("overrides", overrides_result)
        ],
        &is_nil/1
      )

    last_error = if errors == [], do: nil, else: Enum.join(errors, "; ")

    new_snapshot = %{
      shipped: elem(shipped_result, 1),
      operator: elem(operator_result, 1),
      severity_overrides: elem(overrides_result, 1),
      loaded_at: DateTime.utc_now(),
      last_error: last_error
    }

    if state.name == __MODULE__ do
      :persistent_term.put(@snapshot_key, new_snapshot)
    end

    if last_error do
      Logger.warning("MibCatalogLoader reload completed with errors: #{last_error}")
      {%{state | snapshot: new_snapshot}, {:error, last_error}}
    else
      {%{state | snapshot: new_snapshot}, :ok}
    end
  end

  defp load_layer(loader, nif_module, current) do
    case loader.() do
      :none ->
        {:ok, nil}

      {:ok, nil} ->
        {:ok, nil}

      {:ok, {:ref, handle}} when is_map(handle) ->
        {:ok, handle}

      {:ok, bytes} when is_binary(bytes) ->
        sha = sha256_hex(bytes)

        if is_map(current) and current.sha256 == sha do
          {:ok, current}
        else
          install_bytes(nif_module, bytes, sha, current)
        end

      {:ok, path} when is_list(path) ->
        load_layer(fn -> {:ok, IO.iodata_to_binary(path)} end, nif_module, current)

      {:error, reason} ->
        {:error, current, reason}
    end
  rescue
    error -> {:error, current, Exception.message(error)}
  end

  defp install_bytes(nif_module, bytes, sha, current) do
    with {:ok, ref} <- nif_module.load_catalog(bytes),
         {:ok, %{entry_count: count, byte_len: byte_len}} <- nif_module.stats(ref) do
      {:ok,
       %{
         ref: ref,
         sha256: sha,
         entry_count: count,
         byte_len: byte_len,
         loaded_at: DateTime.utc_now()
       }}
    else
      {:error, reason} -> {:error, current, reason}
    end
  end

  defp load_overrides(loader, current) do
    case loader.() do
      {:ok, map} when is_map(map) -> {:ok, map}
      :none -> {:ok, %{}}
      {:error, reason} -> {:error, current, reason}
    end
  rescue
    error -> {:error, current, Exception.message(error)}
  end

  defp error_entry(_layer, {:ok, _}), do: nil
  defp error_entry(layer, {:error, _kept, reason}), do: "#{layer}: #{inspect(reason)}"

  defp lookup_layers(snap, nif_module, oid) do
    case try_layer(snap.operator, nif_module, oid, "operator") do
      {:ok, nil} -> try_layer(snap.shipped, nif_module, oid, "shipped")
      other -> other
    end
  end

  defp try_layer(nil, _nif_module, _oid, _layer), do: {:ok, nil}

  defp try_layer(%{ref: ref}, nif_module, oid, layer) do
    case nif_module.lookup_oid(ref, oid) do
      {:ok, nil} -> {:ok, nil}
      {:ok, entry} when is_map(entry) -> {:ok, Map.put(entry, :layer, layer)}
      {:error, reason} -> {:error, to_string(reason)}
    end
  end

  defp apply_severity_override(nil, _oid, _overrides), do: nil

  defp apply_severity_override(entry, oid, overrides) do
    base_oid = Map.get(entry, :oid) || normalize_oid(oid)

    case Map.get(overrides, base_oid) || Map.get(overrides, normalize_oid(oid)) do
      nil ->
        entry

      override ->
        entry
        |> Map.put(:severity, override)
        |> Map.put(:severity_overridden, true)
    end
  end

  defp normalize_oid(oid) do
    oid |> String.trim() |> String.trim_leading(".")
  end

  @doc "Returns the configured or default shipped catalog path."
  @spec shipped_catalog_path() :: String.t()
  def shipped_catalog_path do
    Application.get_env(:serviceradar_core, :snmp_mib_shipped_catalog_path) ||
      System.get_env("SERVICERADAR_SNMP_MIB_CATALOG") ||
      @default_shipped_catalog_path
  end

  defp default_shipped_loader do
    path = shipped_catalog_path()

    if is_binary(path) and path != "" and File.regular?(path) do
      File.read(path)
    else
      :none
    end
  end

  defp default_operator_loader do
    case Application.get_env(:serviceradar_core, :snmp_mib_operator_catalog_path) do
      path when is_binary(path) and path != "" ->
        if File.regular?(path) do
          File.read(path)
        else
          :none
        end

      _ ->
        ServiceRadar.SNMP.MibCompilerRunner.fetch_operator_layer()
    end
  end

  defp default_overrides_loader do
    if Process.whereis(ServiceRadar.Repo) do
      actor = %{id: "00000000-0000-0000-0000-000000000000", role: :system}

      case MibSeverityOverride.list_all(actor: actor) do
        {:ok, overrides} ->
          {:ok, Map.new(overrides, fn row -> {normalize_oid(row.oid), row.severity} end)}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:ok, %{}}
    end
  end

  defp pubsub_available? do
    is_pid(Process.whereis(ServiceRadar.PubSub))
  end
end
