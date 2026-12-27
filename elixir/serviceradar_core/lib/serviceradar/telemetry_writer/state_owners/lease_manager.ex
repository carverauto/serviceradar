defmodule ServiceRadar.TelemetryWriter.StateOwners.LeaseManager do
  @moduledoc """
  Manages fenced block leases (`0..127`) for block-leased `STATE_V1` families.

  Uses authoritative conditional NATS JetStream KV operations
  (`Nats-Expected-Last-Subject-Sequence` create/update/delete) in
  `SERVICERADAR_WRITER_LEASES` and mirrors acquired leases in a local ETS cache
  for fast inspection. Never grants a lease from local ETS alone: if the KV
  store is unavailable or a conditional write conflicts, acquisition fails
  closed. Fencing tokens strictly increase across replicas, expirations, and
  releases.
  """

  use GenServer

  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetStreamPublish

  @table :serviceradar_telemetry_writer_leases
  @lease_bucket "SERVICERADAR_WRITER_LEASES"
  @default_lease_ttl_ms 30_000
  @default_timeout_ms 5_000
  @wrong_last_sequence_code 10_071

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Looks up the cached local lease for `{family, block}`, or `nil` when unheld."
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
  Reads the current authoritative lease from KV for `{family, block}` and
  refreshes (or evicts) the local ETS cache entry.
  """
  @spec verify_current(atom() | String.t(), non_neg_integer(), keyword()) :: map() | nil
  def verify_current(family, block, opts \\ []) when is_integer(block) and block in 0..127 do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:lookup_authoritative, normalize_family(family), block})
  catch
    :exit, _ -> nil
  end

  @doc """
  Acquires or renews a lease for `{family, block}` via conditional KV CAS,
  bumping the fencing token monotonically on takeover or re-acquisition after
  release. Fails closed when the KV store is unavailable.
  """
  @spec acquire(atom() | String.t(), non_neg_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def acquire(family, block, opts \\ []) when is_integer(block) and block in 0..127 do
    server = Keyword.get(opts, :server, __MODULE__)
    holder = Keyword.get(opts, :holder_id, default_holder_id())
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_lease_ttl_ms)
    GenServer.call(server, {:acquire, normalize_family(family), block, holder, ttl_ms})
  end

  @doc "Conditionally releases a lease held by `holder_id` for `{family, block}`."
  @spec release(atom() | String.t(), non_neg_integer(), keyword()) :: :ok | {:error, term()}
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
       kv_adapter: Keyword.get(opts, :kv_adapter),
       kv_get: Keyword.get(opts, :kv_get),
       kv_put_cas: Keyword.get(opts, :kv_put_cas),
       kv_delete_cas: Keyword.get(opts, :kv_delete_cas),
       timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms)
     }}
  end

  @impl true
  def handle_call({:acquire, family, block, holder, ttl_ms}, _from, state) do
    now_ms = System.system_time(:millisecond)

    case lookup(family, block, state.table) do
      %{holder_id: ^holder, expires_at_ms: expiry} = lease
      when expiry > now_ms + div(ttl_ms, 2) ->
        {:reply, {:ok, lease}, state}

      _ ->
        renew(state, family, block, holder, ttl_ms, now_ms)
    end
  end

  def handle_call({:release, family, block, holder}, _from, state) do
    ets_key = {family, block}
    kv_key = kv_key(family, block)

    result =
      case kv_get(state, kv_key) do
        {:ok, {:ok, seq, %{"holder_id" => ^holder}}} ->
          delete_res = kv_delete_cas(state, kv_key, seq)
          :ets.delete(state.table, ets_key)
          normalize_release(delete_res)

        {:ok, _other} ->
          evict_if_holder(state.table, ets_key, holder)
          :ok

        {:error, reason} ->
          evict_if_holder(state.table, ets_key, holder)
          {:error, reason}
      end

    {:reply, result, state}
  end

  def handle_call({:lookup_authoritative, family, block}, _from, state) do
    now_ms = System.system_time(:millisecond)
    ets_key = {family, block}
    kv_key = kv_key(family, block)

    lease =
      case kv_get(state, kv_key) do
        {:ok, {:ok, seq, entry}} ->
          parsed = entry_to_lease(entry, family, block, seq)

          if is_integer(parsed.expires_at_ms) and parsed.expires_at_ms > now_ms do
            :ets.insert(state.table, {ets_key, parsed})
            parsed
          else
            :ets.delete(state.table, ets_key)
            nil
          end

        {:ok, _missing_or_deleted} ->
          :ets.delete(state.table, ets_key)
          nil

        {:error, _reason} ->
          nil
      end

    {:reply, lease, state}
  end

  defp renew(state, family, block, holder, ttl_ms, now_ms) do
    ets_key = {family, block}
    kv_key = kv_key(family, block)

    result =
      with {:ok, existing} <- kv_get(state, kv_key),
           {:ok, expected_seq, new_lease} <-
             plan_acquire(existing, family, block, holder, now_ms, ttl_ms),
           {:ok, new_rev} <- kv_put_cas(state, kv_key, Jason.encode!(new_lease), expected_seq) do
        lease = Map.put(new_lease, :revision, new_rev)
        :ets.insert(state.table, {ets_key, lease})
        {:ok, lease}
      else
        {:error, :conflict} ->
          :ets.delete(state.table, ets_key)
          {:error, :lease_conflict}

        {:error, {:lease_held, _} = held} ->
          {:error, held}

        {:error, reason} ->
          {:error, reason}
      end

    {:reply, result, state}
  end

  defp plan_acquire(:not_found, family, block, holder, now_ms, ttl_ms) do
    {:ok, 0,
     %{
       family: family,
       block: block,
       fencing_token: 1,
       holder_id: holder,
       expires_at_ms: now_ms + ttl_ms
     }}
  end

  defp plan_acquire({:deleted, seq}, family, block, holder, now_ms, ttl_ms) do
    {:ok, seq,
     %{
       family: family,
       block: block,
       fencing_token: seq + 1,
       holder_id: holder,
       expires_at_ms: now_ms + ttl_ms
     }}
  end

  defp plan_acquire({:ok, seq, entry}, family, block, holder, now_ms, ttl_ms) do
    current_holder = entry["holder_id"]
    current_token = entry["fencing_token"] || 0
    expires_at = entry["expires_at_ms"] || 0

    cond do
      current_holder == holder and expires_at > now_ms ->
        {:ok, seq,
         %{
           family: family,
           block: block,
           fencing_token: max(current_token, 1),
           holder_id: holder,
           expires_at_ms: now_ms + ttl_ms
         }}

      expires_at <= now_ms ->
        {:ok, seq,
         %{
           family: family,
           block: block,
           fencing_token: max(current_token + 1, seq + 1),
           holder_id: holder,
           expires_at_ms: now_ms + ttl_ms
         }}

      true ->
        {:error, {:lease_held, %{holder_id: current_holder, fencing_token: current_token}}}
    end
  end

  defp kv_get(state, key) do
    cond do
      is_function(state.kv_get, 2) ->
        state.kv_get.(state.lease_bucket, key)

      not is_nil(state.kv_adapter) ->
        state.kv_adapter.get(state.lease_bucket, key)

      true ->
        nats_kv_get(state, key)
    end
  catch
    :exit, _ -> {:error, :kv_unavailable}
  end

  defp kv_put_cas(state, key, payload, expected_seq) do
    cond do
      is_function(state.kv_put_cas, 4) ->
        state.kv_put_cas.(state.lease_bucket, key, payload, expected_seq)

      not is_nil(state.kv_adapter) ->
        state.kv_adapter.put_cas(state.lease_bucket, key, payload, expected_seq)

      true ->
        nats_kv_put_cas(state, key, payload, expected_seq)
    end
  catch
    :exit, _ -> {:error, :kv_unavailable}
  end

  defp kv_delete_cas(state, key, expected_seq) do
    cond do
      is_function(state.kv_delete_cas, 3) ->
        state.kv_delete_cas.(state.lease_bucket, key, expected_seq)

      not is_nil(state.kv_adapter) ->
        state.kv_adapter.delete_cas(state.lease_bucket, key, expected_seq)

      true ->
        nats_kv_delete_cas(state, key, expected_seq)
    end
  catch
    :exit, _ -> {:error, :kv_unavailable}
  end

  defp nats_kv_get(state, key) do
    with {:ok, conn} <- state.connect_fun.(),
         body = Jason.encode!(%{"last_by_subj" => "$KV.#{state.lease_bucket}.#{key}"}),
         subject = "$JS.API.STREAM.MSG.GET.KV_#{state.lease_bucket}",
         {:ok, %{body: resp}} <-
           Gnat.request(conn, subject, body, receive_timeout: state.timeout_ms),
         {:ok, decoded} <- Jason.decode(resp) do
      parse_stream_msg(decoded)
    else
      {:error, _} -> {:error, :kv_unavailable}
    end
  end

  defp parse_stream_msg(%{"error" => %{"code" => 404}}), do: {:ok, :not_found}
  defp parse_stream_msg(%{"error" => err}), do: {:error, {:kv_get_failed, err}}

  defp parse_stream_msg(%{"message" => %{"seq" => seq} = msg}) when is_integer(seq) do
    if deleted_marker?(Map.get(msg, "hdrs")) do
      {:ok, {:deleted, seq}}
    else
      with {:ok, raw} <- decode_b64(Map.get(msg, "data", "")),
           {:ok, entry} when is_map(entry) <- Jason.decode(raw) do
        {:ok, {:ok, seq, entry}}
      else
        _ -> {:error, :invalid_lease_entry}
      end
    end
  end

  defp parse_stream_msg(_other), do: {:error, :invalid_lease_entry}

  defp deleted_marker?(hdrs_b64) when is_binary(hdrs_b64) and hdrs_b64 != "" do
    case Base.decode64(hdrs_b64) do
      {:ok, raw} ->
        String.contains?(raw, "KV-Operation: DEL") or String.contains?(raw, "KV-Operation: PURGE")

      :error ->
        false
    end
  end

  defp deleted_marker?(_), do: false

  defp decode_b64(value) when is_binary(value), do: Base.decode64(value)
  defp decode_b64(_), do: :error

  defp nats_kv_put_cas(state, key, payload, expected_seq) do
    case state.connect_fun.() do
      {:ok, conn} ->
        opts = [
          timeout: state.timeout_ms,
          headers: [{"Nats-Expected-Last-Subject-Sequence", Integer.to_string(expected_seq)}],
          request: fn subj, body, req_opts -> Gnat.request(conn, subj, body, req_opts) end
        ]

        case JetStreamPublish.publish_acked("$KV.#{state.lease_bucket}.#{key}", payload, opts) do
          {:ok, %{seq: seq}} ->
            {:ok, seq}

          {:error, {:jetstream, %{"err_code" => @wrong_last_sequence_code}}} ->
            {:error, :conflict}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, _} ->
        {:error, :kv_unavailable}
    end
  end

  defp nats_kv_delete_cas(state, key, expected_seq) do
    case state.connect_fun.() do
      {:ok, conn} ->
        opts = [
          timeout: state.timeout_ms,
          headers: [
            {"KV-Operation", "DEL"},
            {"Nats-Expected-Last-Subject-Sequence", Integer.to_string(expected_seq)}
          ],
          request: fn subj, body, req_opts -> Gnat.request(conn, subj, body, req_opts) end
        ]

        case JetStreamPublish.publish_acked("$KV.#{state.lease_bucket}.#{key}", "", opts) do
          {:ok, %{seq: seq}} ->
            {:ok, seq}

          {:error, {:jetstream, %{"err_code" => @wrong_last_sequence_code}}} ->
            {:error, :conflict}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, _} ->
        {:error, :kv_unavailable}
    end
  end

  defp normalize_release({:ok, _seq}), do: :ok
  defp normalize_release({:error, :conflict}), do: :ok
  defp normalize_release({:error, _} = err), do: err

  defp evict_if_holder(table, ets_key, holder) do
    case :ets.lookup(table, ets_key) do
      [{^ets_key, %{holder_id: ^holder}}] -> :ets.delete(table, ets_key)
      _ -> :ok
    end
  end

  defp entry_to_lease(entry, family, block, seq) do
    %{
      family: family,
      block: block,
      fencing_token: entry["fencing_token"],
      holder_id: entry["holder_id"],
      expires_at_ms: entry["expires_at_ms"],
      revision: seq
    }
  end

  defp kv_key(family, block),
    do: "#{family}.b#{String.pad_leading(Integer.to_string(block), 3, "0")}"

  defp normalize_family(family) when is_atom(family), do: family
  defp normalize_family(family) when is_binary(family), do: String.to_existing_atom(family)
end
