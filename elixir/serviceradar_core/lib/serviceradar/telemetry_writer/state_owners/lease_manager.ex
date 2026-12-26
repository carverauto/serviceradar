defmodule ServiceRadar.TelemetryWriter.StateOwners.LeaseManager do
  @moduledoc """
  Manages fenced block leases (`0..127`) for block-leased `STATE_V1` families.

  Tracks active `{family, block}` leases with strictly increasing fencing tokens
  in a local ETS table (authoritative on this node) and mirrors acquisitions to
  NATS JetStream KV (`SERVICERADAR_WRITER_LEASES`) when a connection is
  available. Exposes `lookup/2` and `acquire/2` in the shape expected by
  `BlockLease.verify/2` and `StateOwners.Router.route/2`.
  """

  use GenServer

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetStreamPublish

  @table :serviceradar_telemetry_writer_leases
  @lease_bucket "SERVICERADAR_WRITER_LEASES"
  @default_lease_ttl_ms 30_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Looks up the current lease for `{family, block}`, or `nil` when unheld."
  @spec lookup(atom() | String.t(), non_neg_integer(), atom()) :: map() | nil
  def lookup(family, block, table \\ @table) when is_integer(block) and block in 0..127 do
    key = {normalize_family(family), block}

    case :ets.lookup(table, key) do
      [{^key, lease}] -> lease
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc """
  Acquires or renews a lease for `{family, block}`, bumping the fencing token
  monotonically when acquired by a new holder or after expiration.
  """
  @spec acquire(atom() | String.t(), non_neg_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acquire(family, block, opts \\ []) when is_integer(block) and block in 0..127 do
    server = Keyword.get(opts, :server, __MODULE__)
    holder = Keyword.get(opts, :holder_id, default_holder_id())
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_lease_ttl_ms)
    GenServer.call(server, {:acquire, normalize_family(family), block, holder, ttl_ms})
  end

  @doc "Releases a lease held by `holder_id` for `{family, block}`."
  @spec release(atom() | String.t(), non_neg_integer(), keyword()) :: :ok
  def release(family, block, opts \\ []) when is_integer(block) and block in 0..127 do
    server = Keyword.get(opts, :server, __MODULE__)
    holder = Keyword.get(opts, :holder_id, default_holder_id())
    GenServer.call(server, {:release, normalize_family(family), block, holder})
  end

  @doc "Default holder identity for this BEAM node."
  @spec default_holder_id() :: String.t()
  def default_holder_id, do: Atom.to_string(node())

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:set, :public, :named_table, read_concurrency: true])
    end

    {:ok,
     %{
       table: table,
       connect_fun: Keyword.get(opts, :connect_fun, &Connection.get/0),
       lease_bucket: Keyword.get(opts, :lease_bucket, @lease_bucket),
       kv_put: Keyword.get(opts, :kv_put)
     }}
  end

  @impl true
  def handle_call({:acquire, family, block, holder, ttl_ms}, _from, state) do
    now_ms = System.system_time(:millisecond)
    key = {family, block}

    current =
      case :ets.lookup(state.table, key) do
        [{^key, lease}] -> lease
        [] -> nil
      end

    lease =
      case current do
        %{holder_id: ^holder, expires_at_ms: exp} = existing when exp > now_ms ->
          %{existing | expires_at_ms: now_ms + ttl_ms}

        %{fencing_token: token, expires_at_ms: exp} when exp <= now_ms ->
          %{
            family: family,
            block: block,
            fencing_token: token + 1,
            holder_id: holder,
            expires_at_ms: now_ms + ttl_ms
          }

        %{fencing_token: token, holder_id: other} when other != holder ->
          {:held, token, other}

        nil ->
          %{
            family: family,
            block: block,
            fencing_token: 1,
            holder_id: holder,
            expires_at_ms: now_ms + ttl_ms
          }
      end

    case lease do
      {:held, token, other} ->
        {:reply, {:error, {:lease_held, %{holder_id: other, fencing_token: token}}}, state}

      new_lease ->
        :ets.insert(state.table, {key, new_lease})
        maybe_persist_lease(state, family, block, new_lease)
        {:reply, {:ok, new_lease}, state}
    end
  end

  def handle_call({:release, family, block, holder}, _from, state) do
    key = {family, block}

    case :ets.lookup(state.table, key) do
      [{^key, %{holder_id: ^holder}}] -> :ets.delete(state.table, key)
      _ -> :ok
    end

    {:reply, :ok, state}
  end

  defp maybe_persist_lease(state, family, block, lease) do
    key = "#{family}.b#{String.pad_leading(Integer.to_string(block), 3, "0")}"
    payload = Jason.encode!(lease)

    cond do
      is_function(state.kv_put, 3) ->
        _ = state.kv_put.(state.lease_bucket, key, payload)

      match?({:ok, _}, state.connect_fun.()) ->
        _ = JetStreamPublish.publish_acked("$KV.#{state.lease_bucket}.#{key}", payload)

      true ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp normalize_family(family) when is_atom(family), do: family
  defp normalize_family(family) when is_binary(family), do: String.to_existing_atom(family)
end
