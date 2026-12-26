defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners do
  @moduledoc """
  Core state owners for the remaining commuting and block-leased `STATE_V1`
  families. Each handler validates its payload and persists through the core
  writer the legacy EventWriter used (see `InventoryAndTelemetryOwners.Persist`);
  every persistence step can be replaced with an `:upsert_fn` option.

  Commuting families: `service_catalog`, `device_snmp_fact`,
  `interface_host_observation`, `netflow_interface_cache`,
  `bgp_routing_observation`, `mtr_path_observation`, `adhoc_scan_result`,
  `exposure_delivery` (DirectSession advisory lock `classid = 74_525`,
  `objid = 0..17`), and `k8s_node_snapshot`.

  Block-leased families: `k8s_public_endpoints`, `bmp_router_state`,
  `bmp_peer_session`. `trace_summary_refresh` is owned by
  `ServiceRadar.TelemetryWriter.TraceSummaryRefreshHandler`.
  """

  alias ServiceRadar.EventWriter.ExposureDelivery
  alias ServiceRadar.TelemetryWriter.StateOwners.BlockLease
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Persist

  @exposure_lock_namespace 74_525
  @exposure_bucket_range 0..17
  @exposure_journal_table "platform.exposure_delivery_batches"
  @max_service_name_length 255

  @doc "Exposure delivery DirectSession advisory lock namespace (`classid`)."
  @spec exposure_lock_namespace() :: pos_integer()
  def exposure_lock_namespace, do: @exposure_lock_namespace

  @doc "Exposure delivery advisory lock lane range (`0..15` live buckets + `16..17` dict lanes)."
  @spec exposure_bucket_range() :: Range.t()
  def exposure_bucket_range, do: @exposure_bucket_range

  @doc "Durable journal table for exposure delivery batches."
  @spec exposure_journal_table() :: String.t()
  def exposure_journal_table, do: @exposure_journal_table

  @doc "Verifies a fenced block lease (see `BlockLease.verify/2`)."
  @spec verify_block_lease(map() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def verify_block_lease(lease, opts \\ []), do: BlockLease.verify(lease, opts)

  @doc """
  `service_catalog` handler: drops blank and over-255-character names and
  records the rest through `ServiceRadar.EventWriter.ServiceCatalog.record/3`
  (which skips cached pairs and upserts `platform.otel_service_catalog`).
  """
  @spec service_catalog(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def service_catalog(payload, opts \\ []) when is_map(payload) do
    signal = get_field(payload, :signal)

    upsert_fn =
      Keyword.get(opts, :upsert_fn, fn sig, names ->
        Persist.service_catalog(sig, names, get_field(payload, :seen_at_ns))
      end)

    names =
      (get_field(payload, :service_names) || [])
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.length(&1) > @max_service_name_length))
      |> Enum.uniq()

    case names do
      [] ->
        {:ok, %{signal: signal, written: 0}}

      names ->
        with {:ok, written} <- upsert_fn.(signal, names),
             do: {:ok, %{signal: signal, written: written}}
    end
  end

  @doc """
  `device_snmp_fact` handler. The payload carries no OID, which
  `ServiceRadar.Inventory.DeviceSNMPFactWriter` requires as identity, so the
  default fails closed with `{:not_configured, :device_snmp_fact}`.
  """
  @spec device_snmp_fact(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def device_snmp_fact(payload, opts \\ []) when is_map(payload) do
    with {:ok, device_uid} <- required_string(payload, :device_uid) do
      key =
        {device_uid, get_field(payload, :partition), get_field(payload, :agent_id),
         get_field(payload, :observed_at_ns)}

      persist(key, payload, opts, fn _p -> Persist.not_configured(:device_snmp_fact) end)
    end
  end

  @doc """
  `interface_host_observation` handler. The payload lacks the interface kind and
  oper state `ServiceRadar.Inventory.HostInterfaceWriter` requires, so the
  default fails closed with `{:not_configured, :interface_host_observation}`.
  """
  @spec interface_host_observation(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def interface_host_observation(payload, opts \\ []) when is_map(payload) do
    with {:ok, device_uid} <- required_string(payload, :device_uid),
         {:ok, host_ip} <- required_string(payload, :host_ip) do
      key =
        {device_uid, get_field(payload, :interface_uid), host_ip,
         get_field(payload, :observed_at_ns)}

      persist(key, payload, opts, fn _p -> Persist.not_configured(:interface_host_observation) end)
    end
  end

  @doc "`netflow_interface_cache` handler (`NetflowInterfaceCacheRefreshWorker`)."
  @spec netflow_interface_cache(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def netflow_interface_cache(payload, opts \\ []) when is_map(payload) do
    with {:ok, exporter_ip} <- required_string(payload, :exporter_ip) do
      key = {exporter_ip, get_field(payload, :if_index)}
      persist(key, payload, opts, &Persist.netflow_interface_cache/1)
    end
  end

  @doc """
  `bgp_routing_observation` handler for one payload or a batch. Rows are keyed
  by `observation_key` (the `bgp_observation_receipts` idempotency key) and the
  whole batch is sorted by lock key before `ServiceRadar.BGP.Ingestor` takes its
  row locks, so concurrent batches never lock rows in opposite orders.
  """
  @spec bgp_routing(map() | [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def bgp_routing(payloads, opts \\ [])

  def bgp_routing(payload, opts) when is_map(payload), do: bgp_routing([payload], opts)

  def bgp_routing(payloads, opts) when is_list(payloads) do
    upsert_fn = Keyword.get(opts, :upsert_fn, fn _keys, attrs -> Persist.bgp_routing(attrs) end)

    with {:ok, attrs} <- collect(payloads, &bgp_attrs/1) do
      sorted = Enum.sort_by(attrs, &Persist.bgp_lock_key/1)
      keys = Enum.map(sorted, & &1.idempotency_key)

      case upsert_fn.(keys, sorted) do
        {:ok, result} -> {:ok, %{keys: keys, result: result}}
        :ok -> {:ok, %{keys: keys, result: :ok}}
        {:error, _} = error -> error
      end
    end
  end

  defp bgp_attrs(payload) do
    with {:ok, _key} <- required_string(payload, :observation_key),
         do: Persist.bgp_attrs(payload)
  end

  @doc "`mtr_path_observation` handler keyed by `trace_id` (Dgraph `MTR_PATH` projection)."
  @spec mtr_path(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def mtr_path(payload, opts \\ []) when is_map(payload) do
    with {:ok, trace_id} <- required_string(payload, :trace_id) do
      persist(trace_id, payload, opts, &Persist.mtr_path/1)
    end
  end

  @doc "`adhoc_scan_result` handler keyed by scan result `id` (`platform.adhoc_scan_results`)."
  @spec adhoc_scan(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def adhoc_scan(payload, opts \\ []) when is_map(payload) do
    with {:ok, id} <- required_string(payload, :id) do
      persist(id, payload, opts, &Persist.adhoc_scan/1)
    end
  end

  @doc """
  `exposure_delivery` handler implementing the DirectSession protocol:

    * acquires the session-level advisory lock (`classid = 74_525`,
      `objid = bucket_id in 0..17`) through `ExposureDelivery.with_lane/3`;
    * uses the ownership probe `with_lane` hands its callback to verify the
      lock **before and after** the chunk write;
    * journals the batch through `:journal_fn` and persists through
      `:persist_chunk_fn`. The real journal is private to `ExposureDelivery`,
      so both default to `{:error, {:not_configured, ...}}`.
  """
  @spec exposure_delivery(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def exposure_delivery(payload, opts \\ []) when is_map(payload) do
    bucket_id = get_field(payload, :bucket_id)

    with :ok <- validate_exposure_bucket(bucket_id),
         {:ok, batch_id} <- required_string(payload, :batch_id) do
      acquire_fn = Keyword.get(opts, :acquire_session_lock_fn, &default_acquire_exposure_lock/2)

      journal_fn =
        Keyword.get(opts, :journal_fn, fn _table, _entry ->
          Persist.not_configured(:exposure_delivery_journal)
        end)

      persist_chunk_fn =
        Keyword.get(opts, :persist_chunk_fn, fn _p ->
          Persist.not_configured(:exposure_delivery_chunk)
        end)

      journal = fn state ->
        journal_fn.(@exposure_journal_table, %{
          batch_id: batch_id,
          bucket_id: bucket_id,
          state: state
        })
      end

      acquire_fn.({@exposure_lock_namespace, bucket_id}, fn locked ->
        check_lock_fn = Keyword.get(opts, :check_lock_fn, locked)

        with :ok <- check_lock_fn.(),
             :ok <- journal.("started"),
             :ok <- persist_chunk_fn.(payload),
             :ok <- check_lock_fn.(),
             :ok <- journal.("completed") do
          {:ok,
           %{
             batch_id: batch_id,
             bucket_id: bucket_id,
             lock_namespace: @exposure_lock_namespace,
             journal_table: @exposure_journal_table,
             status: :completed
           }}
        end
      end)
    end
  end

  @doc "`k8s_node_snapshot` handler keyed by `{cluster_id, snapshot_at_ns}` (`Processors.K8sNodes`)."
  @spec k8s_node_snapshot(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def k8s_node_snapshot(payload, opts \\ []) when is_map(payload) do
    with {:ok, cluster_id} <- required_string(payload, :cluster_id) do
      key = {cluster_id, get_field(payload, :snapshot_at_ns)}
      persist(key, payload, opts, &Persist.k8s_node_snapshot/1)
    end
  end

  @doc "Block-leased `k8s_public_endpoints` full-cluster snapshot handler."
  @spec k8s_public_endpoints(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def k8s_public_endpoints(payload, opts \\ []) when is_map(payload) do
    with {:ok, lease} <- verify_block_lease(Keyword.get(opts, :lease), opts),
         {:ok, cluster_id} <- required_string(payload, :cluster_id),
         {:ok, res} <-
           persist(
             {cluster_id, get_field(payload, :snapshot_at_ns)},
             payload,
             opts,
             &Persist.k8s_public_endpoints/1
           ) do
      {:ok, Map.put(res, :fencing_token, lease.fencing_token)}
    end
  end

  @doc "Block-leased `bmp_router_state` handler keyed by `{router_id, stream_sequence}`."
  @spec bmp_router_state(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def bmp_router_state(payload, opts \\ []) when is_map(payload) do
    with {:ok, lease} <- verify_block_lease(Keyword.get(opts, :lease), opts),
         {:ok, router_id} <- required_string(payload, :router_id),
         {:ok, res} <-
           persist(
             {router_id, get_field(payload, :stream_sequence)},
             payload,
             opts,
             &Persist.bmp_router_state/1
           ) do
      {:ok, Map.put(res, :fencing_token, lease.fencing_token)}
    end
  end

  @doc "Block-leased `bmp_peer_session` handler keyed by `{router_id, peer_ip, peer_as}`."
  @spec bmp_peer_session(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def bmp_peer_session(payload, opts \\ []) when is_map(payload) do
    stream_seq = get_in(opts, [:envelope, :source_sequence])

    with {:ok, lease} <- verify_block_lease(Keyword.get(opts, :lease), opts),
         {:ok, router_id} <- required_string(payload, :router_id),
         {:ok, peer_ip} <- required_string(payload, :peer_ip),
         {:ok, res} <-
           persist(
             {router_id, peer_ip, get_field(payload, :peer_as)},
             payload,
             opts,
             &Persist.bmp_peer_session(&1, stream_seq)
           ) do
      {:ok, Map.put(res, :fencing_token, lease.fencing_token)}
    end
  end

  defp persist(key, payload, opts, default_fn) do
    upsert_fn = Keyword.get(opts, :upsert_fn, fn _key, p -> default_fn.(p) end)

    case upsert_fn.(key, payload) do
      {:ok, result} -> {:ok, %{key: key, result: result}}
      :ok -> {:ok, %{key: key, result: :ok}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp collect(payloads, fun) do
    payloads
    |> Enum.reduce_while({:ok, []}, fn payload, {:ok, acc} ->
      case fun.(payload) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  defp validate_exposure_bucket(bucket_id) when bucket_id in @exposure_bucket_range, do: :ok
  defp validate_exposure_bucket(bucket_id), do: {:error, {:invalid_exposure_bucket, bucket_id}}

  defp default_acquire_exposure_lock({_namespace, lane}, fun) do
    ExposureDelivery.with_lane(lane, fn locked -> fun.(locked) end)
  end

  defp required_string(map, key) do
    case get_field(map, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_required_field, key}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:missing_required_field, key}}
    end
  end

  defp get_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
