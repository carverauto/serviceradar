defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Persist do
  @moduledoc """
  Default persistence for the `InventoryAndTelemetryOwners` families, wired to
  the core functions the legacy Elixir EventWriter used for the same state.

  Families whose `StateInput` payload does not carry what the core writer needs
  (`device_snmp_fact` has no OID, `interface_host_observation` has no interface
  kind or oper state, and the exposure delivery journal is private to
  `ServiceRadar.EventWriter.ExposureDelivery`) return
  `{:error, {:not_configured, family}}` rather than acknowledging silently.
  """

  alias ServiceRadar.BGP.Ingestor
  alias ServiceRadar.EventWriter.BulkInsert
  alias ServiceRadar.EventWriter.Processors.K8sNodes
  alias ServiceRadar.EventWriter.Processors.K8sPublicEndpoints
  alias ServiceRadar.EventWriter.ServiceCatalog
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Projector
  alias ServiceRadar.Observability.MtrGraph
  alias ServiceRadar.Observability.NetflowInterfaceCacheRefreshWorker

  @signals %{"logs" => :logs, "traces" => :traces, "metrics" => :metrics}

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
        {:ok,
         %{
           timestamp: payload |> field(:observed_at_ns) |> ns_time() |> minute_bucket(),
           source_protocol: blank_to(field(payload, :origin), "netflow"),
           as_path: as_path,
           bgp_communities: List.wrap(metadata["bgp_communities"]),
           src_ip: blank_to(field(payload, :peer_ip), nil),
           dst_ip: blank_to(field(payload, :prefix), nil),
           bytes: 0,
           packets: max(field(payload, :event_count) || 0, 1),
           idempotency_key: field(payload, :observation_key),
           metadata:
             metadata
             |> Map.delete("as_path")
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

  @doc "Families without a faithful core writer fail closed."
  @spec not_configured(atom()) :: {:error, {:not_configured, atom()}}
  def not_configured(family), do: {:error, {:not_configured, family}}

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
