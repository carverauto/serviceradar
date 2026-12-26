defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Persist do
  @moduledoc """
  Default persistence for all `InventoryAndTelemetryOwners` families, wired
  directly to core Repo/Ash writers (never EventWriter `.process_batch/1`).
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.BGP.Ingestor
  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.EventWriter.ExposureDelivery
  alias ServiceRadar.EventWriter.Processors.K8sNodes
  alias ServiceRadar.EventWriter.Processors.K8sPublicEndpoints
  alias ServiceRadar.EventWriter.ServiceCatalog
  alias ServiceRadar.Inventory.DeviceSNMPFact
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.Observability.MtrGraph
  alias ServiceRadar.Observability.NetflowInterfaceCacheRefreshWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner

  @signals %{"logs" => :logs, "traces" => :traces, "metrics" => :metrics}
  @oper_statuses %{
    "up" => 1,
    "down" => 2,
    "testing" => 3,
    "unknown" => 4,
    "dormant" => 5,
    "notpresent" => 6,
    "lowerlayerdown" => 7
  }
  @snmp_replace_fields [
    :oid_name,
    :value,
    :data_type,
    :snmp_profile_id,
    :plugin_package_id,
    :collected_at,
    :updated_at
  ]

  @doc "Records service names for a signal in `platform.otel_service_catalog`."
  @spec service_catalog(String.t(), [String.t()], integer() | nil) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def service_catalog(signal, names, seen_at_ns) do
    case Map.fetch(@signals, signal) do
      {:ok, atom} ->
        ServiceCatalog.record(atom, Enum.map(names, &%{service_name: &1}),
          now: ns_time(seen_at_ns)
        )

      :error ->
        {:error, {:invalid_signal, signal}}
    end
  end

  @doc "Records an observed `(exporter, ifIndex)` pair in `platform.netflow_interface_cache`."
  @spec netflow_interface_cache(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def netflow_interface_cache(payload) do
    NetflowInterfaceCacheRefreshWorker.record_observed_interface_pairs([
      %{
        sampler_address: field(payload, :exporter_ip),
        ocsf_payload: %{"connection_info" => %{"input_snmp" => field(payload, :if_index)}}
      }
    ])
  end

  @doc """
  Builds the `ServiceRadar.BGP.Ingestor` attributes for a `BgpRoutingObservation`,
  with the timestamp bucketed to the minute as the ingestor stores it.
  """
  @spec bgp_attrs(map()) :: {:ok, map()} | {:error, term()}
  def bgp_attrs(payload) do
    metadata = decode_json(field(payload, :metadata_json))

    case metadata["as_path"] do
      [_ | _] = as_path ->
        bytes = non_neg_int(metadata["bytes"]) || 0

        packets =
          case Map.fetch(metadata, "packets") do
            {:ok, value} -> non_neg_int(value) || 0
            :error -> non_neg_int(field(payload, :event_count)) || 0
          end

        bgp_communities =
          metadata["bgp_communities"]
          |> List.wrap()
          |> Enum.filter(&(is_integer(&1) and &1 >= 0))

        {:ok,
         %{
           timestamp: payload |> field(:observed_at_ns) |> ns_time() |> minute_bucket(),
           source_protocol: blank_to(field(payload, :origin), "netflow"),
           as_path: as_path,
           bgp_communities: bgp_communities,
           src_ip: blank_to(field(payload, :peer_ip), nil),
           dst_ip: blank_to(field(payload, :prefix), nil),
           bytes: bytes,
           packets: packets,
           idempotency_key: field(payload, :observation_key),
           metadata:
             metadata
             |> Map.drop(["as_path", "bytes", "packets", "bgp_communities"])
             |> Map.put("sampler_address", field(payload, :router_ip))
         }}

      _ ->
        {:error, {:missing_as_path, field(payload, :observation_key)}}
    end
  end

  @doc "Lock-order key for BGP observation attributes (matches the ingestor's ordering)."
  @spec bgp_lock_key(map()) :: term()
  def bgp_lock_key(attrs), do: {Ingestor.conflict_key(attrs), attrs.idempotency_key || ""}

  @doc "Upserts BGP observations (already sorted by lock key) through the ingestor."
  @spec bgp_routing([map()]) :: {:ok, [term()]} | {:error, term()}
  def bgp_routing(attrs), do: Ingestor.batch_upsert_observations(attrs)

  @doc "Projects an MTR trace's hops onto Dgraph `MTR_PATH` edges."
  @spec mtr_path(map()) :: :ok | {:error, term()}
  def mtr_path(payload) do
    case decode_json_any(field(payload, :hops_json)) do
      hops when is_list(hops) ->
        MtrGraph.project_traces([%{"trace" => %{"hops" => hops}}], %{
          agent_id: field(payload, :agent_id)
        })

      _ ->
        {:error, {:invalid_hops_json, field(payload, :trace_id)}}
    end
  end

  @doc "Inserts one ad-hoc scan result row into `platform.adhoc_scan_results`."
  @spec adhoc_scan(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def adhoc_scan(payload) do
    case Ecto.UUID.dump(field(payload, :id) || "") do
      {:ok, id} ->
        row = %{
          id: id,
          time: payload |> field(:timestamp_ns) |> ns_time(),
          scan_run_id: dump_or_nil(field(payload, :scan_run_id)),
          agent_id: field(payload, :agent_id) || "",
          gateway_id: blank_to(field(payload, :gateway_id), nil),
          partition: blank_to(field(payload, :partition), nil),
          target_ip: field(payload, :target_ip) || "",
          mode: field(payload, :mode) || "",
          port: field(payload, :port),
          available: field(payload, :available) == true,
          response_ms: field(payload, :response_ms),
          service: blank_to(field(payload, :service), nil)
        }

        {count, _} = BulkInsert.insert_all("adhoc_scan_results", [row], on_conflict: :nothing)
        {:ok, count}

      :error ->
        {:error, {:invalid_scan_result_id, field(payload, :id)}}
    end
  end

  @doc "Applies a full-cluster node snapshot through `Processors.K8sNodes`."
  @spec k8s_node_snapshot(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def k8s_node_snapshot(payload) do
    data =
      Jason.encode!(%{
        "cluster_id" => field(payload, :cluster_id),
        "generated_at" => payload |> field(:snapshot_at_ns) |> ns_time() |> DateTime.to_iso8601(),
        "nodes" => List.wrap(decode_json_any(field(payload, :nodes_json)))
      })

    K8sNodes.ingest_snapshot(%{data: data, metadata: %{}})
  end

  @doc "Applies a public endpoints snapshot through `Processors.K8sPublicEndpoints`."
  @spec k8s_public_endpoints(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def k8s_public_endpoints(payload) do
    hints = decode_json(field(payload, :correlation_hints_json))

    data =
      then(
        %{
          "cluster_id" => field(payload, :cluster_id),
          "generated_at" =>
            payload |> field(:snapshot_at_ns) |> ns_time() |> DateTime.to_iso8601(),
          "endpoints" => List.wrap(decode_json_any(field(payload, :endpoints_json)))
        },
        &if(map_size(hints) > 0, do: Map.put(&1, "correlation_hints", hints), else: &1)
      )

    K8sPublicEndpoints.ingest_message(%{
      data: data,
      metadata: %{headers: source_headers(field(payload, :source))}
    })
  end

  @doc "Projects a BMP router state event."
  @spec bmp_router_state(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def bmp_router_state(payload) do
    with {:ok, event} <-
           payload
           |> field(:payload_json)
           |> decode_json()
           |> Projector.parse_router_event(stream_seq: field(payload, :stream_sequence)) do
      Projector.project_router_events([event])
    end
  end

  @doc "Projects a BMP peer session event; `stream_seq` is the envelope source sequence."
  @spec bmp_peer_session(map(), non_neg_integer() | nil) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def bmp_peer_session(payload, stream_seq) do
    with {:ok, event} <-
           payload
           |> field(:payload_json)
           |> decode_json()
           |> Projector.parse_peer_event(stream_seq: stream_seq) do
      Projector.project_peer_events([event])
    end
  end

  @doc """
  Upserts SNMP device facts decoded from `facts_json` into
  `platform.device_snmp_facts` (`ServiceRadar.Inventory.DeviceSNMPFact`).
  """
  @spec device_snmp_fact(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def device_snmp_fact(payload) do
    device_uid = field(payload, :device_uid)
    collected_at = ns_time(field(payload, :observed_at_ns))
    now = DateTime.utc_now()

    case decode_json_any(field(payload, :facts_json)) do
      facts when is_list(facts) ->
        upsert_snmp_facts(facts, device_uid, collected_at, now)

      %{} = fact ->
        upsert_snmp_facts([fact], device_uid, collected_at, now)

      _ ->
        {:error, {:invalid_facts_json, device_uid}}
    end
  end

  defp upsert_snmp_facts(facts, device_uid, collected_at, now) do
    rows =
      facts
      |> Enum.filter(&is_map/1)
      |> Enum.flat_map(fn fact ->
        case blank_to(field(fact, :oid), nil) do
          nil ->
            []

          oid ->
            oid_index = to_string(field(fact, :oid_index) || "")

            [
              %{
                id:
                  deterministic_uuid_v7(
                    dt_to_ms(collected_at),
                    "device-snmp-fact:#{device_uid}:#{oid}:#{oid_index}"
                  ),
                device_uid: device_uid,
                oid: oid,
                oid_index: oid_index,
                oid_name: blank_to(field(fact, :oid_name), oid),
                data_type: blank_to(field(fact, :data_type), "unknown"),
                value: to_string(field(fact, :value) || ""),
                snmp_profile_id: parse_uuid(field(fact, :snmp_profile_id)),
                plugin_package_id: parse_uuid(field(fact, :plugin_package_id)),
                collected_at: collected_at,
                inserted_at: now,
                updated_at: now
              }
            ]
        end
      end)
      |> Enum.uniq_by(&{&1.device_uid, &1.oid, &1.oid_index})

    if rows == [] do
      {:error, {:missing_oid, device_uid}}
    else
      {count, _} =
        Repo.insert_all(DeviceSNMPFact, rows,
          on_conflict: {:replace, @snmp_replace_fields},
          conflict_target: [:device_uid, :oid, :oid_index],
          returning: false
        )

      {:ok, count}
    end
  end

  @doc """
  Persists a host interface observation decoded from `attributes_json` via
  `ServiceRadar.Inventory.Interface` `:observe_host`.
  """
  @spec interface_host_observation(map()) :: {:ok, non_neg_integer()} | {:error, term()}
  def interface_host_observation(payload) do
    attrs = decode_json(field(payload, :attributes_json))
    if_name = blank_to(attrs["if_name"] || attrs["interface"], nil)
    kind = blank_to(attrs["interface_kind"], nil)
    oper_state = Map.get(@oper_statuses, attrs["oper_state"])
    if_index = field(payload, :if_index)
    seen = payload |> field(:observed_at_ns) |> ns_time() |> DateTime.truncate(:second)

    cond do
      is_nil(if_name) or is_nil(kind) or is_nil(oper_state) ->
        {:error, {:invalid_interface_host_observation, field(payload, :device_uid)}}

      not (is_integer(if_index) and if_index > 0) ->
        {:error, {:invalid_if_index, if_index}}

      true ->
        row =
          Map.merge(
            %{
              device_id: field(payload, :device_uid),
              agent_id: blank_to(attrs["agent_id"], nil),
              gateway_id: blank_to(attrs["gateway_id"], nil),
              partition: blank_to(field(payload, :partition), "default"),
              timestamp: seen,
              created_at: seen,
              interface_uid: blank_to(field(payload, :interface_uid), "ifindex:#{if_index}"),
              if_index: if_index,
              if_name: if_name,
              if_oper_status: oper_state,
              interface_kind: kind,
              if_phys_address: blank_to(attrs["interface_mac"] || attrs["mac"], nil),
              metadata: %{"source" => "state_v1"}
            },
            Interface.initial_oper_status_timestamps(oper_state, seen)
          )

        case Ash.bulk_create([row], Interface, :observe_host,
               actor: SystemActor.system(:telemetry_writer_state_owner),
               return_errors?: true,
               stop_on_error?: false
             ) do
          %Ash.BulkResult{error_count: 0, records: records} ->
            {:ok, length(List.wrap(records))}

          %Ash.BulkResult{error_count: count, errors: errors} ->
            {:error, {:interface_host_observation_failed, count, errors}}
        end
    end
  end

  @doc """
  Journals an exposure delivery batch in `platform.exposure_delivery_batches`.
  Dictionary lanes (`16..17`) have no row in that table and return `:ok`.
  """
  @spec exposure_journal(String.t(), map()) :: :ok | {:error, term()}
  def exposure_journal(_table, %{bucket_id: bucket}) when bucket in 16..17, do: :ok

  def exposure_journal(_table, %{bucket_id: bucket, batch_id: batch_id, state: "started"})
      when bucket in 0..15 do
    op_id = Ecto.UUID.dump!(exposure_operation_id(batch_id))
    hash = Base.encode16(:crypto.hash(:sha256, batch_id), case: :lower)

    sql = """
    INSERT INTO platform.exposure_delivery_batches
      (bucket, stream_sequences, phase, operation_id, payload_hash)
    VALUES ($1::int, ARRAY[]::bigint[], 'capturing', $2::uuid, $3::text)
    ON CONFLICT (bucket) DO NOTHING
    """

    case Repo.query(sql, [bucket, op_id, hash]) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> {:error, :exposure_delivery_busy}
      {:error, reason} -> {:error, reason}
    end
  end

  def exposure_journal(_table, %{bucket_id: bucket, batch_id: batch_id, state: "completed"})
      when bucket in 0..15 do
    op_id = Ecto.UUID.dump!(exposure_operation_id(batch_id))

    case Repo.query(
           "DELETE FROM platform.exposure_delivery_batches WHERE bucket = $1::int AND operation_id = $2::uuid",
           [bucket, op_id]
         ) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def exposure_journal(_table, entry), do: {:error, {:invalid_exposure_journal_entry, entry}}

  @doc """
  Persists an exposure delivery chunk through `ExposureDelivery.persist/3`
  under the caller's session-lock ownership probe.
  """
  @spec exposure_chunk(map(), (-> :ok | {:error, term()})) :: :ok | {:error, term()}
  def exposure_chunk(payload, locked) when is_map(payload) and is_function(locked, 0) do
    raw = field(payload, :payload_json)
    dataset = exposure_dataset(field(payload, :kind))

    case decode_json_any(raw) do
      rows when is_list(rows) ->
        normalize_exposure_result(ExposureDelivery.persist(dataset, rows, locked))

      %{"rows" => rows} when is_list(rows) ->
        normalize_exposure_result(ExposureDelivery.persist(dataset, rows, locked))

      _ ->
        {:error, {:invalid_exposure_payload, field(payload, :batch_id)}}
    end
  end

  defp normalize_exposure_result(:ok), do: :ok
  defp normalize_exposure_result({:ok, _}), do: :ok
  defp normalize_exposure_result({:error, _} = error), do: error

  defp exposure_dataset(:EXPOSURE_DELIVERY_KIND_DIMENSIONS), do: :exposure_dimensions
  defp exposure_dataset(:EXPOSURE_DELIVERY_KIND_SNAPSHOT), do: :exposure_snapshots
  defp exposure_dataset(_), do: :exposure_transitions

  defp exposure_operation_id(batch_id) do
    ts_ms =
      case PromotionAlertOwner.uuid_v7_timestamp_ms(batch_id) do
        {:ok, embedded} -> embedded
        :error -> 0
      end

    deterministic_uuid_v7(ts_ms, "exposure-op:#{batch_id}")
  end

  defp deterministic_uuid_v7(ts_ms, source) when is_integer(ts_ms) and is_binary(source) do
    clamped = ts_ms |> max(0) |> min(0xFFFF_FFFF_FFFF)

    <<_high4::4, rand_a::12, _top2::2, rand_b::62, _rest::bitstring>> =
      :crypto.hash(:sha256, source)

    Ecto.UUID.load!(<<clamped::48-big, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

  defp dt_to_ms(%DateTime{} = dt), do: dt |> DateTime.to_unix(:millisecond) |> max(0)

  defp non_neg_int(value) when is_integer(value) and value >= 0, do: value
  defp non_neg_int(_), do: nil

  defp parse_uuid(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp parse_uuid(_), do: nil

  defp source_headers("agent:" <> agent_id = identity),
    do: [{"sr-ingest-identity", identity}, {"sr-agent-id", agent_id}]

  defp source_headers(_source), do: []

  defp minute_bucket(%DateTime{} = dt),
    do: %{DateTime.truncate(dt, :second) | second: 0, microsecond: {0, 6}}

  defp ns_time(ns) when is_integer(ns) and ns > 0, do: DateTime.from_unix!(ns, :nanosecond)
  defp ns_time(_), do: DateTime.utc_now()

  defp dump_or_nil(value) do
    case Ecto.UUID.dump(value || "") do
      {:ok, bin} -> bin
      :error -> nil
    end
  end

  defp decode_json(json) do
    case decode_json_any(json) do
      %{} = map -> map
      _ -> %{}
    end
  end

  defp decode_json_any(json) when is_binary(json) and json != "" do
    case Jason.decode(json) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp decode_json_any(_), do: nil

  defp blank_to(value, default) when is_binary(value) do
    case String.trim(value) do
      "" -> default
      trimmed -> trimmed
    end
  end

  defp blank_to(_value, default), do: default

  defp field(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
