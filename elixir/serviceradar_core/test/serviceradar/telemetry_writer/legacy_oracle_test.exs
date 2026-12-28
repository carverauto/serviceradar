defmodule ServiceRadar.TelemetryWriter.LegacyOracleTest do
  use ExUnit.Case, async: false

  alias Opentelemetry.Proto, as: OT
  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsServiceRequest
  alias Opentelemetry.Proto.Collector.Trace.V1.ExportTraceServiceRequest
  alias Opentelemetry.Proto.Common.V1, as: Common
  alias Opentelemetry.Proto.Logs.V1, as: Logs
  alias Opentelemetry.Proto.Metrics.V1, as: Metrics
  alias Opentelemetry.Proto.Trace.V1, as: Trace
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias ServiceRadar.EventWriter.Processors, as: P
  alias Serviceradar.Metric.V1, as: Batch

  @moduletag :db_free

  setup_all do
    root =
      case System.get_env("TEST_SRCDIR") do
        nil -> Path.expand("../../../../..", __DIR__)
        dir -> Path.join(dir, System.fetch_env!("TEST_WORKSPACE"))
      end

    path = Path.join(root, "rust/telemetry-writer/fixtures/oracle/manifest.json")
    %{"cases" => cases} = path |> File.read!() |> Jason.decode!()
    %{samples: Map.new(cases, &{&1["id"], &1})}
  end

  defp wire(sample, bytes) do
    headers = %{
      "sr-log-schema" => sample["log_schema"],
      "sr-ingest-identity" => "agent-example-01",
      "sr-agent-id" =>
        if(sample["id"] == "logs_snmp_traps_zstd", do: "", else: "agent-example-01"),
      "sr-partition" => "default"
    }

    headers = if sample["id"] == "control_signals_k8s_public_endpoints", do: %{}, else: headers

    %{
      data: bytes,
      metadata: %{
        subject: sample["subject"],
        received_at: ~U[2026-01-15 12:00:00.123456Z],
        headers: headers
      }
    }
  end

  defp wire(sample), do: wire(sample, sample["payload_raw"] || Jason.encode!(sample["payload"]))

  defp expected(sample, table) do
    [%{"rows" => [row]}] = Enum.filter(sample["expected"]["tables"], &(&1["table"] == table))
    row
  end

  defp compare(row, sample, table, differences \\ []) do
    fields = Map.new(row, fn {k, v} -> {to_string(k), v} end)
    contract = expected(sample, table)
    generated = if String.starts_with?(sample["id"], "horizon."), do: [], else: ["id"]
    shared = Map.drop(contract, generated ++ ["created_at"] ++ differences)

    shared =
      if sample["id"] == "events_axis_mqtt", do: Map.delete(shared, "event_type"), else: shared

    mismatches =
      for {key, value} <- shared,
          actual <- [Map.get(fields, key, :missing)],
          canonical(sample["id"], key, actual, value) !=
            canonical(sample["id"], key, value, value),
          do: {key, actual, value}

    assert mismatches == [],
           "#{sample["id"]}/#{table} (field, legacy, shared) #{inspect(mismatches, limit: :infinity)}"
  end

  defp canonical(name, key, actual, expected) do
    value = normalize(actual, expected)

    case {name, key} do
      {"flows_enriched_with_starrocks", field} when field in ["src_mac", "dst_mac"] ->
        String.replace(value, ":", "")

      {"flows_enriched_with_starrocks", "dst_service_label"} ->
        String.downcase(value)

      {"flows_enriched_with_starrocks", "dst_service_source"} when value == "iana" ->
        "well_known_port"

      {"events_axis_mqtt", "observables"} ->
        Enum.sort(Enum.map(value, &endpoint_observable/1))

      {name, "device"} when name in ["events_axis_mqtt", "events_falco_dual_logs_and_events"] ->
        Map.delete(value, "uid")

      {"events_axis_mqtt", "metadata"} ->
        value
        |> Map.drop(~w(event_type logged_time))
        |> update_in(["service_radar"], &Map.delete(&1, "event_type"))

      {"events_falco_dual_logs_and_events", "metadata"} ->
        value
        |> Map.reject(fn {k, v} -> k == "tags" and v == [] end)
        |> update_in(["service_radar"], fn fields ->
          fields
          |> Map.drop(~w(source_log_id device_uid agent_id))
          |> Map.reject(fn {_, v} -> is_nil(v) end)
        end)
        |> update_in(["security_signal"], fn signal -> Map.put_new(signal, "attacks", []) end)
        |> update_in(["finding_info"], &Map.drop(&1, ~w(group_uid uid)))
        |> update_in(["security_signal"], &Map.delete(&1, "finding_uid"))

      _ ->
        value
    end
  end

  defp endpoint_observable(%{"type_id" => 3, "type" => "MAC Address", "name" => mac}),
    do: {"mac", "MAC Address", 21, mac}

  defp endpoint_observable(%{"type_id" => 2, "type" => "IP Address", "name" => ip} = obs)
       when not is_map_key(obs, "value"), do: {"ip", "IP Address", 2, ip}

  defp endpoint_observable(%{"name" => name, "type" => type, "type_id" => id, "value" => value}),
    do: {name, type, id, value}

  defp normalize(%DateTime{} = value, _) do
    {us, _} = value.microsecond
    %{value | microsecond: {us, 6}} |> DateTime.to_naive() |> NaiveDateTime.to_string()
  end

  defp normalize(<<_::128>> = bytes, <<_::288>>), do: Ecto.UUID.load!(bytes)
  defp normalize(nil, ""), do: ""

  defp normalize(value, <<prefix, _::binary>>) when prefix in [123, 91] and is_binary(value),
    do: Jason.decode!(value)

  defp normalize(value, <<prefix, _::binary>>)
       when prefix in [123, 91] and (is_map(value) or is_list(value)),
       do: value |> Jason.encode!() |> Jason.decode!()

  defp normalize(value, _) when is_float(value) and trunc(value) == value,
    do: to_string(trunc(value))

  defp normalize(value, _) when is_map(value) or is_list(value), do: value
  defp normalize(value, _), do: to_string(value)

  defp value(text), do: %Common.AnyValue{value: {:string_value, text}}

  defp attributes(map) do
    for {key, text} <- map, is_binary(text), do: %Common.KeyValue{key: key, value: value(text)}
  end

  defp resource(p) do
    %OT.Resource.V1.Resource{
      attributes:
        attributes(%{
          "service.name" => p["service_name"],
          "service.instance.id" => p["service_instance_id"]
        })
    }
  end

  defp id(nil), do: ""
  defp id(hex), do: Base.decode16!(hex, case: :mixed)

  for name <- ~w(logs_otlp_normalized logs_snmp_traps_zstd) do
    test "#{name} matches the log manifest", %{samples: samples} do
      name = unquote(name)
      sample = Map.fetch!(samples, name)
      p = sample["payload"]

      record = %Logs.LogRecord{
        body: value(p["body"]),
        time_unix_nano: p["time_unix_nano"],
        observed_time_unix_nano: 1_768_478_400_123_456_000,
        severity_text: p["severity_text"],
        severity_number: Logs.SeverityNumber.key(p["severity_number"]),
        trace_id: id(p["trace_id_hex"]),
        span_id: id(p["span_id_hex"]),
        attributes:
          attributes(%{
            "source_ip" => p["source_ip"],
            "host.name" => p["host_name"],
            "serviceradar.ingest.subject" => "forged",
            "serviceradar.column.source_ip" => if(p["trace_id_hex"], do: p["source_ip"]),
            "serviceradar.column.service_name" => if(p["trace_id_hex"], do: p["service_name"])
          })
      }

      scope = %Logs.ScopeLogs{log_records: [record]}
      logs = %Logs.ResourceLogs{resource: resource(p), scope_logs: [scope]}
      bytes = ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{resource_logs: [logs]})
      [row] = P.Logs.parse_message(wire(sample, bytes))
      differences = if name == "logs_snmp_traps_zstd", do: ["source"], else: []
      compare(row, sample, "logs", differences)
    end
  end

  test "JSON log promotion inputs retain the unredacted body", %{samples: samples} do
    for name <- ~w(logs_json_unredacted_d10_and_promotion promotion_without_alert) do
      sample = Map.fetch!(samples, name)
      compare(P.Logs.parse_message(wire(sample)), sample, "logs")
    end
  end

  defp entries(map), do: for({k, v} <- map || %{}, do: %Batch.StringMapEntry{key: k, value: v})

  defp batch(sample) do
    p = sample["payload"]
    [m] = p["metrics"]
    [point] = m["points"]

    resource = %Batch.MetricResource{
      service_name: p["service_name"] || "",
      device_id: p["device_id"] || "",
      gateway_id: p["gateway_id"] || "",
      agent_id: p["agent_id"] || "",
      partition: p["partition"] || ""
    }

    reading = %Batch.MetricPoint{
      value: point["value"] || 0.0,
      raw_value: point["raw_value"] || "",
      observed_at_unix_nano: point["observed_at_unix_nano"],
      attributes: entries(point["attributes"]),
      metadata: entries(point["metadata"])
    }

    metric = %Batch.Metric{
      name: m["metric_name"],
      metric_type: m["metric_type"],
      kind: Batch.MetricKind.key(m["kind"]),
      unit: m["unit"] || "",
      points: [reading],
      metadata: entries(m["metadata"])
    }

    identity =
      if p["source"],
        do: %Batch.IngestIdentity{
          source: p["source"],
          producer_kind: "agent",
          producer_id: p["agent_id"],
          payload_kind: p["schema_version"]
        }

    bytes =
      Batch.MetricBatch.encode(%Batch.MetricBatch{
        ingest_identity: identity,
        schema_version: p["schema_version"],
        resource: resource,
        emitted_at_unix_nano: p["emitted_at_unix_nano"],
        metrics: [metric]
      })

    wire(sample, bytes)
  end

  test "numeric samples match the shared metric row", %{samples: samples} do
    numeric = samples["metrics_numeric_batch"]
    [row] = P.Metrics.parse_message(batch(numeric))
    assert P.Metrics.numeric_row?(row)
    compare(row, numeric, "timeseries_metrics")
  end

  test "non-numeric SNMP facts retain the raw value", %{samples: samples} do
    fact = samples["metrics_non_numeric_snmp_fact"]
    [row] = P.Metrics.parse_message(batch(fact))
    refute P.Metrics.numeric_row?(row)
    assert row.metadata["raw_value"] == hd(hd(fact["payload"]["metrics"])["points"])["raw_value"]
  end

  test "derived span fields match the manifest", %{samples: samples} do
    derived = samples["otel_metrics_derived"]
    [span] = P.OtelMetrics.parse_message(batch(derived))
    assert expected(derived, "otel_metrics")["unit"] == "ms"
    compare(span, derived, "otel_metrics", ["unit"])
  end

  test "OTLP histogram retains bucket identity and canonical attributes hash", %{samples: samples} do
    sample = samples["otel_metrics_points_and_hash_v2"]
    p = sample["payload"]

    point = %Metrics.HistogramDataPoint{
      count: p["count"],
      sum: p["value"],
      bucket_counts: p["bucket_counts"],
      explicit_bounds: p["explicit_bounds"],
      attributes: attributes(p["attributes"]),
      time_unix_nano: p["time_unix_nano"],
      start_time_unix_nano: p["start_time_unix_nano"]
    }

    histogram = %Metrics.Histogram{
      data_points: [point],
      aggregation_temporality: Metrics.AggregationTemporality.key(p["aggregation_temporality"])
    }

    metric = %Metrics.Metric{
      name: p["metric_name"],
      unit: p["unit"],
      data: {:histogram, histogram}
    }

    scope = %Metrics.ScopeMetrics{
      scope: %Common.InstrumentationScope{name: p["scope_name"]},
      metrics: [metric]
    }

    metrics = %Metrics.ResourceMetrics{resource: resource(p), scope_metrics: [scope]}

    bytes =
      ExportMetricsServiceRequest.encode(%ExportMetricsServiceRequest{
        resource_metrics: [metrics]
      })

    [row] = P.OtelMetrics.parse_message(wire(sample, bytes))
    compare(row, sample, "otel_metric_points")
    assert Jason.decode!(row.bucket_counts) == p["bucket_counts"]
  end

  test "only the valid OTLP trace has a usable span key", %{samples: samples} do
    for name <- ~w(otel_traces_valid_span otel_traces_zero_trace_id_rejected) do
      sample = Map.fetch!(samples, name)
      p = sample["payload"]

      span = %Trace.Span{
        kind: Trace.Span.SpanKind.key(2),
        name: p["span_name"],
        trace_id: id(p["trace_id_hex"]),
        span_id: id(p["span_id_hex"]),
        start_time_unix_nano: p["start_time_unix_nano"],
        end_time_unix_nano: p["end_time_unix_nano"]
      }

      spans = %Trace.ResourceSpans{
        resource: resource(p),
        scope_spans: [%Trace.ScopeSpans{spans: [span]}]
      }

      bytes =
        ExportTraceServiceRequest.encode(%ExportTraceServiceRequest{resource_spans: [spans]})

      [row] = P.OtelTraces.parse_message(wire(sample, bytes))

      case sample["expected"]["outcome"] do
        "ack_unstored" -> assert is_nil(row.trace_id)
        "stored" -> compare(row, sample, "otel_traces")
      end
    end
  end

  test "flow direction and counters match the network activity row", %{samples: samples} do
    sample = samples["flows_enriched_with_starrocks"]
    p = sample["payload"]

    json =
      Map.merge(p, %{
        "src_addr" => p["src_ip"],
        "dst_addr" => p["dst_ip"],
        "protocol" => p["proto"],
        "input_snmp" => p["in_if"],
        "output_snmp" => p["out_if"],
        "flow_source" => "NetFlow v9",
        "sampler_address" => p["sampler_ip"],
        "timestamp" => "2026-01-15T12:00:00.123456Z"
      })

    row =
      ServiceRadar.EventWriter.FlowEnrichment.with_provider_cache(
        fn -> P.Flows.parse_message(wire(sample, Jason.encode!(json))) end,
        provider_lookup: fn _ -> nil end
      )

    network = row.ocsf_payload

    row =
      Map.merge(row, %{
        flow_source: network["flow_source"],
        input_snmp: network["connection_info"]["input_snmp"],
        output_snmp: network["connection_info"]["output_snmp"]
      })

    snapshot_fields = ~w(device_uid app src_mac_vendor dst_mac_vendor attribution_version)
    compare(row, sample, "ocsf_network_activity", snapshot_fields)
  end

  for {name, processor} <- [
        {"events_axis_mqtt", P.AxisMqttEvents},
        {"events_falco_dual_logs_and_events", P.FalcoEvents},
        {"events_powerdns_class_4003", P.Events},
        {"horizon.outage", P.Events},
        {"horizon.bgp_anomaly", P.Events}
      ] do
    test "#{name} retains the shared OCSF event", %{samples: samples} do
      sample = Map.fetch!(samples, unquote(name))
      row = unquote(processor).parse_message(wire(sample))
      raw = Jason.decode!(row.raw_data)

      row =
        Map.merge(row, %{
          source: raw["source"] || row.log_provider,
          src_endpoint_ip: raw["src_endpoint_ip"] || row.src_endpoint["ip"]
        })

      compare(event_fields(row, unquote(processor)), sample, "events")
    end
  end

  defp event_fields(row, P.AxisMqttEvents) do
    notification = row.unmapped["notification"]
    assert row.message == "AXIS event: #{notification["topic"]} (active)"
    assert row.device["uid"] == "axis:cam-example-01"
    assert is_binary(row.metadata["logged_time"])
    metadata = Map.delete(row.metadata, "logged_time")

    Map.merge(row, %{
      message: notification["data"]["message"],
      metadata: metadata,
      source_type: metadata["service_radar"]["source_type"]
    })
  end

  defp event_fields(row, P.FalcoEvents) do
    Map.merge(row, %{
      source_type: row.metadata["service_radar"]["source_type"],
      event_type: row.metadata["rule"]
    })
  end

  defp event_fields(row, P.Events), do: row

  test "Trivy event retains the report classification", %{samples: samples} do
    sample = samples["control_signals_trivy"]
    event = P.TrivyReports.parse_message(wire(sample))
    log = expected(sample, "logs")
    assert Jason.decode!(event.raw_data) == Jason.decode!(log["attributes"])
    assert event.log_provider == log["source"]
    assert String.starts_with?(event.message, log["body"])
    assert event.severity == log["severity_text"]
  end

  test "RUM beacons match the shared row", %{samples: samples} do
    sample = samples["misc_rum_beacon"]
    compare(P.RumBeacons.parse_message(wire(sample)), sample, "rum_beacons")
  end

  test "availability transition fields match the manifest", %{samples: samples} do
    sample = samples["misc_availability_transition"]

    compare(
      P.AvailabilityTransitions.parse_message(wire(sample)),
      sample,
      "device_availability_transitions"
    )
  end

  test "MTR trace and hop fields match the manifest", %{samples: samples} do
    sample = samples["misc_mtr_trace_and_hops"]
    %{payload: payload, status: status} = P.Mtr.parse_message(wire(sample))

    payload =
      update_in(payload, ["trace", "timestamp"], fn iso ->
        {:ok, instant, 0} = DateTime.from_iso8601(iso)
        DateTime.to_unix(instant, :nanosecond)
      end)

    assert {:ok, %{traces: [trace], hops: [hop]}} =
             ServiceRadar.Observability.MtrMetricsIngestor.rows(payload, status)

    assert trace.total_hops == 0
    compare(trace, sample, "mtr_traces", ["total_hops"])
    compare(hop, sample, "mtr_hops", ["trace_id"])
    assert trace.id == hop.trace_id
  end

  test "scan target matches the producer", %{samples: samples} do
    sample = samples["misc_adhoc_scan"]
    scan = P.AdhocScan.parse_message(wire(sample))
    assert Map.delete(scan, "__message_uuid") == sample["payload"]
    assert Ecto.UUID.cast!(scan["__message_uuid"])
  end

  test "inventory and exposure decoders retain source keys", %{samples: samples} do
    sample = samples["control_signals_k8s_nodes"]
    %{nodes: [node]} = P.K8sNodes.parse_message(wire(sample))

    assert node |> Map.take([:name, :internal_ip, :ready]) |> Jason.encode!() |> Jason.decode!() ==
             hd(sample["payload"]["nodes"])

    assert node.cluster_id == sample["payload"]["cluster_id"]
    assert DateTime.to_iso8601(node.snapshot_at) == sample["payload"]["generated_at"]
    sample = samples["control_signals_k8s_public_endpoints"]
    %{endpoints: [ep]} = P.K8sPublicEndpoints.parse_message(wire(sample))

    assert ep
           |> Map.take([:cluster_id, :service_name, :ip, :port, :protocol])
           |> Jason.encode!()
           |> Jason.decode!() ==
             hd(sample["payload"]["endpoints"])

    sample = samples["exposure_transitions_starrocks_on"]

    assert {:ok, [%{kind: :fact, fact: fact, history: history}]} =
             P.ExposureTransitions.decode([wire(sample)])

    assert fact["transition_seq"] == sample["payload"]["transition_seq"]
    assert fact["state"] == 1
    assert history["payload"] == sample["payload"]
    sample = samples["exposure_dimensions_starrocks_on"]
    assert {:ok, [{:cve, ordinal, dim}]} = P.ExposureDimensions.decode([wire(sample)])
    assert ordinal == sample["payload"]["cve_ord"]
    expected_dim = Map.drop(sample["payload"], ["schema_version", "dimension"])
    assert dim == %{expected_dim | "updated_at" => "2026-01-15 12:00:00"}
  end

  test "BMP and analytics preserve router, peer and prediction identities", %{samples: samples} do
    sample = samples["control_signals_bmp_router_state"]
    assert {:ok, router} = P.BmpRouterState.parse_message(wire(sample))
    assert router.event == sample["payload"]["event"]
    assert DateTime.to_iso8601(router.timestamp) == sample["payload"]["timestamp"]
    assert router.router_ip == sample["payload"]["router_ip"]
    assert router.connection_id == sample["payload"]["connection_id"]
    sample = samples["control_signals_bmp_peer_event"]
    p = Jason.decode!(sample["payload_raw"])
    peer = Map.merge(p, %{"router_addr" => p["router_ip"], "peer_addr" => p["peer_ip"]})
    row = P.AnalyticsSignals.parse_message(wire(sample, Jason.encode!(peer)))
    assert row.type_uid == 100_811
    routing = Map.drop(row.unmapped, ["router_addr", "peer_addr"])

    compare(
      Map.put(routing, "time", row.time),
      sample,
      "bmp_routing_events",
      ~w(severity_id message metadata raw_data)
    )

    event = %{
      row
      | unmapped: routing,
        raw_data: Map.drop(Jason.decode!(row.raw_data), ["router_addr", "peer_addr"])
    }

    causal_fields =
      ~w(type_uid activity_name severity_id severity status_id status message metadata
                       src_endpoint device log_provider log_version source source_type src_endpoint_ip event_type)

    compare(event, sample, "events", causal_fields)
    sample = samples["control_signals_analytics"]
    row = P.AnalyticsSignals.parse_message(wire(sample))
    assert row.unmapped == sample["payload"]
  end

  defp edge(bytes) do
    %Serviceradar.Edge.V1.EdgeRecordV1{
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      projected_row_count: 1,
      projected_write_bytes: byte_size(bytes),
      uncompressed_size: byte_size(bytes),
      payload: bytes
    }
  end

  test "edge batch projects the attested metric row", %{samples: samples} do
    sample = samples["edge_record_bulk_single_pass"]
    p = sample["payload"]
    bytes = batch(%{sample | "payload" => p["metric_batch"]}).data
    assert {:ok, decoded} = ServiceRadar.Edge.MetricsBatchProjection.decode(edge(bytes))

    attested = %{
      decoded
      | ingress_id: p["event_id"],
        ingress_timestamp_unix_nano: 1_768_478_400_123_456_000
    }

    [row] = P.Metrics.parse_message(wire(sample, Batch.MetricBatch.encode(attested)))
    assert is_nil(row.device_id)
    compare(row, sample, "timeseries_metrics", ["device_id"])
  end

  test "edge add-on payload and routing survive decoding", %{samples: samples} do
    sample = samples["edge_addon"]
    a = sample["payload"]["addon"]

    bytes =
      AddonRecordV1.encode(%AddonRecordV1{
        addon_id: a["id"],
        addon_version: a["version"],
        instance: a["instance"],
        seq: a["seq"],
        payload: a["body"]
      })

    assert {:ok, record} = ServiceRadar.Edge.Projectors.AddonRecord.decode(edge(bytes))
    [publish] = sample["expected"]["publishes"]
    assert ServiceRadar.Edge.AddonRecordsStream.subject(record.addon_id) == publish["subject"]
    assert record.payload == publish["payload"]
    headers = Map.new(publish["headers"], fn [k, v] -> {k, v} end)
    assert record.addon_id == headers["Sr-Addon-Id"]
    assert record.addon_version == headers["Sr-Addon-Version"]
    assert record.instance == headers["Sr-Addon-Instance"]
    assert to_string(record.seq) == headers["Sr-Addon-Seq"]
  end

  test "malformed and unknown recovery records cannot project", %{samples: samples} do
    bytes = samples["edge_record_refusal_dlq"]["payload_raw"]
    assert {:error, _} = ServiceRadar.Edge.RecordValidate.validate_bytes(bytes)
    p = samples["edge_record_recovery_defer_retry"]["payload"]

    assert :error =
             ServiceRadar.Edge.ContractCatalog.projector(
               {p["contract_id"], p["contract_version"]}
             )
  end
end
