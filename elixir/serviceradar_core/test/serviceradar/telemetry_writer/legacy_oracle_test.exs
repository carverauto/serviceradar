defmodule ServiceRadar.TelemetryWriter.LegacyOracleTest do
  use ExUnit.Case, async: false

  alias Opentelemetry.Proto, as: OT
  alias Opentelemetry.Proto.Common.V1, as: Common
  alias Opentelemetry.Proto.Logs.V1, as: Logs
  alias Opentelemetry.Proto.Metrics.V1, as: Metrics
  alias Opentelemetry.Proto.Trace.V1, as: Trace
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
    %{data: bytes, metadata: %{subject: sample["subject"], headers: %{"sr-log-schema" => sample["log_schema"]}}}
  end

  defp wire(sample), do: wire(sample, sample["payload_raw"] || Jason.encode!(sample["payload"]))

  defp expected(sample, table) do
    [%{"rows" => [row]}] = Enum.filter(sample["expected"]["tables"], &(&1["table"] == table))
    row
  end

  defp compare(row, expected, keys) do
    for key <- keys do
      assert to_string(Map.fetch!(row, key)) == Map.fetch!(expected, Atom.to_string(key))
    end
  end

  defp value(text), do: %Common.AnyValue{value: {:string_value, text}}

  defp attributes(map) do
    for {key, text} <- map, is_binary(text), do: %Common.KeyValue{key: key, value: value(text)}
  end

  defp resource(p) do
    %OT.Resource.V1.Resource{
      attributes: attributes(%{"service.name" => p["service_name"], "service.instance.id" => p["service_instance_id"]})
    }
  end

  defp id(nil), do: ""
  defp id(hex), do: Base.decode16!(hex, case: :mixed)

  test "normalized and trap log records retain service, body and severity", %{samples: samples} do
    for name <- ~w(logs_otlp_normalized logs_snmp_traps_zstd) do
      sample = Map.fetch!(samples, name)
      p = sample["payload"]

      record = %Logs.LogRecord{
        body: value(p["body"]),
        time_unix_nano: p["time_unix_nano"],
        severity_text: p["severity_text"],
        severity_number: Logs.SeverityNumber.key(p["severity_number"]),
        trace_id: id(p["trace_id_hex"]),
        span_id: id(p["span_id_hex"]),
        attributes: attributes(%{
          "source_ip" => p["source_ip"],
          "serviceradar.column.service_name" => p["service_name"]
        })
      }

      scope = %Logs.ScopeLogs{log_records: [record]}
      logs = %Logs.ResourceLogs{resource: resource(p), scope_logs: [scope]}
      bytes = OT.Collector.Logs.V1.ExportLogsServiceRequest.encode(%OT.Collector.Logs.V1.ExportLogsServiceRequest{resource_logs: [logs]})
      [row] = P.Logs.parse_message(wire(sample, bytes))
      compare(row, expected(sample, "logs"), ~w(service_name severity_text body)a)
      if p["trace_id_hex"], do: compare(row, expected(sample, "logs"), [:trace_id, :span_id])
    end
  end

  test "JSON log promotion inputs retain the unredacted body", %{samples: samples} do
    for name <- ~w(logs_json_unredacted_d10_and_promotion promotion_without_alert) do
      sample = Map.fetch!(samples, name)
      compare(P.Logs.parse_message(wire(sample)), expected(sample, "logs"), [:body, :service_name])
    end
  end

  defp entries(map), do: for({k, v} <- map || %{}, do: %Batch.StringMapEntry{key: k, value: v})

  defp batch(sample) do
    p = sample["payload"]
    [m] = p["metrics"]
    [point] = m["points"]
    resource = %Batch.MetricResource{
      service_name: p["service_name"] || "", device_id: p["device_id"] || "",
      gateway_id: p["gateway_id"] || "", agent_id: p["agent_id"] || "", partition: p["partition"] || ""
    }
    reading = %Batch.MetricPoint{
      value: point["value"] || 0.0, raw_value: point["raw_value"] || "",
      observed_at_unix_nano: point["observed_at_unix_nano"],
      attributes: entries(point["attributes"]), metadata: entries(point["metadata"])
    }
    metric = %Batch.Metric{
      name: m["metric_name"], metric_type: m["metric_type"], kind: Batch.MetricKind.key(m["kind"]),
      unit: m["unit"] || "", points: [reading], metadata: entries(m["metadata"])
    }
    bytes = Batch.MetricBatch.encode(%Batch.MetricBatch{
      schema_version: p["schema_version"], resource: resource,
      emitted_at_unix_nano: p["emitted_at_unix_nano"], metrics: [metric]
    })
    wire(sample, bytes)
  end

  test "numeric samples, SNMP facts and derived spans remain distinct", %{samples: samples} do
    numeric = samples["metrics_numeric_batch"]
    [row] = P.Metrics.parse_message(batch(numeric))
    assert P.Metrics.numeric_row?(row)
    compare(row, expected(numeric, "timeseries_metrics"), ~w(metric_name gateway_id agent_id value unit)a)

    fact = samples["metrics_non_numeric_snmp_fact"]
    [row] = P.Metrics.parse_message(batch(fact))
    refute P.Metrics.numeric_row?(row)
    assert row.metadata["raw_value"] == hd(hd(fact["payload"]["metrics"])["points"])["raw_value"]

    derived = samples["otel_metrics_derived"]
    [span] = P.OtelMetrics.parse_message(batch(derived))
    compare(span, expected(derived, "otel_metrics"), ~w(service_name span_name trace_id span_id metric_type)a)
  end

  test "OTLP histogram retains bucket identity and canonical attributes hash", %{samples: samples} do
    sample = samples["otel_metrics_points_and_hash_v2"]
    p = sample["payload"]
    point = %Metrics.HistogramDataPoint{
      count: p["count"], sum: p["value"], bucket_counts: p["bucket_counts"],
      explicit_bounds: p["explicit_bounds"], attributes: attributes(p["attributes"]),
      time_unix_nano: p["time_unix_nano"], start_time_unix_nano: p["start_time_unix_nano"]
    }
    histogram = %Metrics.Histogram{
      data_points: [point], aggregation_temporality: Metrics.AggregationTemporality.key(p["aggregation_temporality"])
    }
    metric = %Metrics.Metric{name: p["metric_name"], unit: p["unit"], data: {:histogram, histogram}}
    scope = %Metrics.ScopeMetrics{scope: %Common.InstrumentationScope{name: p["scope_name"]}, metrics: [metric]}
    metrics = %Metrics.ResourceMetrics{resource: resource(p), scope_metrics: [scope]}
    bytes = OT.Collector.Metrics.V1.ExportMetricsServiceRequest.encode(%OT.Collector.Metrics.V1.ExportMetricsServiceRequest{resource_metrics: [metrics]})
    [row] = P.OtelMetrics.parse_message(wire(sample, bytes))
    compare(row, expected(sample, "otel_metric_points"), ~w(metric_name metric_type service_name attributes_hash count sum)a)
    assert Jason.decode!(row.bucket_counts) == p["bucket_counts"]
  end

  test "only the valid OTLP trace has a usable span key", %{samples: samples} do
    for name <- ~w(otel_traces_valid_span otel_traces_zero_trace_id_rejected) do
      sample = Map.fetch!(samples, name)
      p = sample["payload"]
      span = %Trace.Span{
        name: p["span_name"], trace_id: id(p["trace_id_hex"]), span_id: id(p["span_id_hex"]),
        start_time_unix_nano: p["start_time_unix_nano"], end_time_unix_nano: p["end_time_unix_nano"]
      }
      spans = %Trace.ResourceSpans{resource: resource(p), scope_spans: [%Trace.ScopeSpans{spans: [span]}]}
      bytes = OT.Collector.Trace.V1.ExportTraceServiceRequest.encode(%OT.Collector.Trace.V1.ExportTraceServiceRequest{resource_spans: [spans]})
      [row] = P.OtelTraces.parse_message(wire(sample, bytes))
      case sample["expected"]["outcome"] do
        "ack_unstored" -> assert is_nil(row.trace_id)
        "stored" -> compare(row, expected(sample, "otel_traces"), ~w(trace_id span_id service_name name)a)
      end
    end
  end

  test "flow direction and counters match the network activity row", %{samples: samples} do
    sample = samples["flows_enriched_with_starrocks"]
    p = sample["payload"]
    json = Map.merge(p, %{"src_addr" => p["src_ip"], "dst_addr" => p["dst_ip"], "protocol" => p["proto"]})
    row = ServiceRadar.EventWriter.FlowEnrichment.with_provider_cache(
      fn -> P.Flows.parse_message(wire(sample, Jason.encode!(json))) end,
      provider_lookup: fn _ -> nil end
    )
    compare(row, expected(sample, "ocsf_network_activity"),
      ~w(src_endpoint_ip dst_endpoint_ip src_endpoint_port dst_endpoint_port protocol_num bytes_total packets_total)a)
  end

  test "event sources retain OCSF classifications and messages", %{samples: samples} do
    for {name, processor, fields} <- [
          {"events_axis_mqtt", P.AxisMqttEvents, [:class_uid, :log_provider]},
          {"events_falco_dual_logs_and_events", P.FalcoEvents, [:message, :log_provider, :severity_id]},
          {"horizon.outage", P.Events, [:message, :class_uid, :log_name]},
          {"horizon.bgp_anomaly", P.Events, [:message, :class_uid, :log_name]}
        ] do
      sample = Map.fetch!(samples, name)
      compare(processor.parse_message(wire(sample)), expected(sample, "events"), fields)
    end

    sample = samples["control_signals_trivy"]
    event = P.TrivyReports.parse_message(wire(sample))
    log = expected(sample, "logs")
    assert event.log_provider == log["source"]
    assert String.starts_with?(event.message, log["body"])
    assert event.severity == log["severity_text"]
  end

  test "beacon, transition, MTR and scan keep their observation identity", %{samples: samples} do
    sample = samples["misc_rum_beacon"]
    compare(P.RumBeacons.parse_message(wire(sample)), expected(sample, "rum_beacons"),
      ~w(web_property_id beacon_id host url path)a)
    sample = samples["misc_availability_transition"]
    compare(P.AvailabilityTransitions.parse_message(wire(sample)), expected(sample, "device_availability_transitions"),
      ~w(device_uid from_state to_state rule)a)
    sample = samples["misc_mtr_trace_and_hops"]
    %{payload: payload, status: status} = P.Mtr.parse_message(wire(sample))
    assert {:ok, %{traces: [trace], hops: [hop]}} = ServiceRadar.Observability.MtrMetricsIngestor.rows(payload, status)
    compare(trace, expected(sample, "mtr_traces"), ~w(target_ip agent_id gateway_id target)a)
    compare(hop, expected(sample, "mtr_hops"), ~w(addr hop_number target_ip)a)
    assert trace.id == hop.trace_id
    sample = samples["misc_adhoc_scan"]
    scan = P.AdhocScan.parse_message(wire(sample))
    assert scan["target_ip"] == sample["payload"]["target_ip"]
    assert Ecto.UUID.cast!(scan["__message_uuid"])
  end

  test "inventory and exposure decoders retain source keys", %{samples: samples} do
    sample = samples["control_signals_k8s_nodes"]
    %{nodes: [node]} = P.K8sNodes.parse_message(wire(sample))
    assert node.name == hd(sample["payload"]["nodes"])["name"]
    sample = samples["control_signals_k8s_public_endpoints"]
    %{endpoints: [ep]} = P.K8sPublicEndpoints.parse_message(wire(sample))
    assert ep.service_name == hd(sample["payload"]["endpoints"])["service_name"]
    sample = samples["exposure_transitions_starrocks_on"]
    assert {:ok, [%{kind: :fact, fact: fact}]} = P.ExposureTransitions.decode([wire(sample)])
    assert fact["transition_seq"] == sample["payload"]["transition_seq"]
    assert fact["state"] == 1
    sample = samples["exposure_dimensions_starrocks_on"]
    assert {:ok, [{:cve, ordinal, dim}]} = P.ExposureDimensions.decode([wire(sample)])
    assert ordinal == sample["payload"]["cve_ord"]
    assert dim["epss_score"] == sample["payload"]["epss_score"]
  end

  test "BMP and analytics preserve router, peer and prediction identities", %{samples: samples} do
    sample = samples["control_signals_bmp_router_state"]
    assert {:ok, router} = P.BmpRouterState.parse_message(wire(sample))
    assert router.router_ip == sample["payload"]["router_ip"]
    assert router.connection_id == sample["payload"]["connection_id"]
    sample = samples["control_signals_bmp_peer_event"]
    p = Jason.decode!(sample["payload_raw"])
    peer = Map.merge(p, %{"router_addr" => p["router_ip"], "peer_addr" => p["peer_ip"]})
    row = P.AnalyticsSignals.parse_message(wire(sample, Jason.encode!(peer)))
    compare(row, expected(sample, "events"), [:class_uid, :log_name])
    assert to_string(row.unmapped["peer_asn"]) == expected(sample, "bmp_routing_events")["peer_asn"]
    sample = samples["control_signals_analytics"]
    row = P.AnalyticsSignals.parse_message(wire(sample))
    assert row.unmapped["series_key"] == sample["payload"]["series_key"]
  end
end
