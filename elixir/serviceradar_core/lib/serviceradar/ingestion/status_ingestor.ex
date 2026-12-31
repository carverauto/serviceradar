defmodule ServiceRadar.Ingestion.StatusIngestor do
  @moduledoc "Status persistence and publication, executed only in admission workers."

  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Ingestion.TelemetryLog
  alias ServiceRadar.Ingestion.TelemetryMetadata
  alias ServiceRadar.Inventory.DiscoveryIngestor
  alias ServiceRadar.NATS.JetStreamPublish
  alias ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore, as: L2SnapshotStore
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.Routing.SnapshotIngestor, as: RoutingSnapshotIngestor
  alias ServiceRadar.Observability.AnomalyDetection.SeriesKey
  alias ServiceRadar.Observability.CausalPredictionSubject

  require Logger

  @addon_source_prefix "addon:"
  @plugin_source_prefix "plugin:"
  @addon_ocsf_subject "pdns.ocsf"
  @addon_otel_log_subject "logs.otel.addon"
  @collector_ocsf_subject "events.ocsf.collector.v1"
  @plugin_otel_log_subject "logs.otel.plugin"
  @telemetry_batch_received [
    :serviceradar,
    :event_writer,
    :attributed_flow,
    :batch_received
  ]

  def ingest(status, opts \\ []), do: process(status, opts)

  defp process(%{source: @addon_source_prefix <> addon_id} = status, opts) do
    handle_package_telemetry(status, :addon, addon_id, opts)
  end

  defp process(%{source: @plugin_source_prefix <> plugin_id} = status, opts) do
    handle_package_telemetry(status, :plugin, plugin_id, opts)
  end

  defp process(%{service_type: "mapper_run_status"} = status, _opts) do
    MapperResultsIngestor.record_job_run_status(status)
  end

  defp process(%{service_type: "mapper_l2_inventory"} = status, opts) do
    L2SnapshotStore.ingest_status(status, opts)
  end

  defp process(%{service_type: "mapper_routing_snapshot"} = status, opts) do
    RoutingSnapshotIngestor.ingest_status(status, opts)
  end

  defp process(%{service_name: service_name} = status, _opts)
       when service_name in ["agent", :agent] do
    # The agent capability status carries per-add-on state in its payload; record it
    # in the add-on status read model (issue 3425, task 7.2). No-op when there are no
    # add-ons in the payload.
    ServiceRadar.Plugins.AddonStatusIngestor.ingest(status)
  end

  defp process(_status, _opts), do: :ok

  @doc false
  def emit_flow_attribution_committed(%{
        event_count: event_count,
        dropped_since_last: dropped,
        partition_id: partition_id,
        agent_id: agent_id
      }) do
    :telemetry.execute(
      @telemetry_batch_received,
      %{count: 1, event_count: event_count, dropped_since_last: dropped},
      %{partition_id: partition_id, agent_id: agent_id}
    )
  end

  defp handle_package_telemetry(status, producer_type, producer_id, opts) do
    partition_id = status[:partition] || "default"
    agent_id = status[:agent_id]
    message = status[:message]

    metadata = %{
      producer_type: producer_type,
      producer_id: producer_id,
      partition_id: partition_id,
      agent_id: agent_id,
      gateway_id: status[:gateway_id],
      source_ip: status[:source_ip]
    }

    case decode_addon_telemetry_batch(message) do
      {:ok, %TelemetryBatch{} = batch} ->
        publish_batch(batch, metadata, opts)

      :error ->
        Logger.warning(
          "StatusHandler: failed to decode add-on TelemetryBatch",
          partition_id: partition_id,
          agent_id: agent_id,
          producer_type: producer_type,
          producer_id: producer_id,
          message_size: byte_size_or_nil(message)
        )

        {:error, :addon_telemetry_decode_failed}
    end
  end

  defp decode_addon_telemetry_batch(message) when is_binary(message) and byte_size(message) > 0 do
    case TelemetryBatch.decode(message) do
      {:ok, %TelemetryBatch{} = batch} -> {:ok, batch}
      %TelemetryBatch{} = batch -> {:ok, batch}
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp decode_addon_telemetry_batch(_), do: :error

  @doc false
  def publish_batch(%TelemetryBatch{records: records} = batch, metadata, opts) do
    records
    |> Stream.with_index()
    |> Enum.reduce_while(:ok, fn {record, index}, :ok ->
      case publish_package_telemetry_record(record, batch, metadata, [{:index, index} | opts]) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp publish_package_telemetry_record(%TelemetryRecord{} = record, batch, metadata, opts) do
    cond do
      ocsf_record?(record) ->
        publish_ocsf_telemetry_record(record, batch, metadata, opts)

      otel_log_record?(record) ->
        publish_otel_log_telemetry_record(record, batch, metadata, opts)

      discovery_record?(record) and not Keyword.get(opts, :current_state, true) ->
        count_unpublished_payload_kind(record, metadata, :superseded_by_newer_state)

      discovery_record?(record) ->
        case DiscoveryIngestor.ingest(record.payload, metadata) do
          {:error, reason} -> maybe_return_transport_error(reason, opts)
          _other -> :ok
        end

      handled_off_this_path?(record) ->
        count_unpublished_payload_kind(record, metadata, :handled_elsewhere)

      true ->
        drop_unknown_payload_kind(record, metadata)
    end
  end

  # Payload kinds that legitimately reach this function and are consumed
  # somewhere else, so arriving here is not a fault.
  #
  # SERVICERADAR_METRICS is the volume case.
  # `ServiceRadar.Edge.Projectors.TelemetryBatch` publishes them before this
  # route and then calls in with the same records. Treating them as unknown
  # would log a warning per metric record from every Rust add-on in the fleet.
  #
  # The OTLP kinds ride AddonService.RelayOtlp rather than StreamTelemetry, so
  # they should not appear in a batch at all -- but they are a known kind that
  # belongs elsewhere, not an unrecognized one, and the distinction is worth
  # keeping in the telemetry.
  # Device observations an add-on made about OTHER hosts. Unlike every other kind
  # on this path they are INVENTORY, not observability, so they leave here for
  # DiscoveryIngestor rather than a JetStream subject.
  defp discovery_record?(%TelemetryRecord{payload_kind: :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1}),
    do: true

  defp discovery_record?(%TelemetryRecord{payload_kind: 8}), do: true
  defp discovery_record?(_record), do: false

  defp handled_off_this_path?(%TelemetryRecord{payload_kind: kind}) do
    kind in [
      :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS,
      7,
      :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1,
      9,
      :TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
      3,
      :TELEMETRY_PAYLOAD_KIND_OTLP_LOGS,
      4,
      :TELEMETRY_PAYLOAD_KIND_OTLP_METRICS,
      5,
      :TELEMETRY_PAYLOAD_KIND_OTLP_DERIVED_METRIC,
      6
    ]
  end

  # A payload kind nothing on this path recognizes.
  #
  # This used to be a bare `true -> :ok`, which meant an add-on could ship a new
  # payload kind, have every record discarded, and see the service report
  # HEALTHY -- the failure is indistinguishable from an add-on that produced
  # nothing. Say it out loud instead.
  #
  # Unthrottled, matching drop_misbucketed_metric/2 directly above. After the
  # handled_off_this_path?/1 enumeration the remaining case is a genuinely
  # unrecognized kind, which means a version skew between an add-on and core --
  # rare, and worth one line per occurrence while it lasts.
  defp drop_unknown_payload_kind(%TelemetryRecord{} = record, metadata) do
    count_unpublished_payload_kind(record, metadata, :unknown_payload_kind)

    Logger.warning(
      "StatusHandler: dropped an add-on telemetry record with an unrecognized payload kind",
      payload_kind: inspect(record.payload_kind),
      producer_type: metadata.producer_type,
      producer_id: metadata.producer_id,
      partition_id: metadata.partition_id,
      agent_id: metadata.agent_id
    )

    :ok
  end

  defp count_unpublished_payload_kind(%TelemetryRecord{} = record, metadata, reason) do
    :telemetry.execute(
      [:serviceradar, :status_handler, :addon_telemetry, :unpublished],
      %{count: 1},
      %{
        reason: reason,
        payload_kind: record.payload_kind,
        producer_id: metadata.producer_id,
        partition_id: metadata.partition_id
      }
    )

    :ok
  end

  defp publish_ocsf_telemetry_record(
         %TelemetryRecord{payload: payload} = record,
         batch,
         metadata,
         opts
       ) do
    with {:ok, event} <- TelemetryFields.decode(payload),
         :ok <- ensure_ocsf_shape(event, metadata),
         {:ok, enriched} <- TelemetryMetadata.enrich_ocsf_event(event, record, batch, metadata) do
      if anomaly_verdict?(enriched) do
        publish_edge_anomaly_verdict(enriched, metadata, opts)
      else
        publish_or_report(
          "OCSF",
          ocsf_subject(metadata, enriched),
          TelemetryFields.encode!(enriched),
          metadata,
          opts
        )
      end
    else
      # A mis-bucketed metric is dropped at the source, not republished. It is not
      # a transport failure, so ack it (:ok) rather than logging a publish error.
      {:drop, :misbucketed_metric} ->
        :ok

      {:error, reason} ->
        log_package_telemetry_publish_failure("OCSF", reason, metadata)
    end
  end

  # The prediction owner consumes edge verdicts with the same series key as
  # centrally generated signals. Keep the two wire formats on distinct subjects.
  defp anomaly_verdict?(event) when is_map(event) do
    Map.get(event, "signal_type") in ["causal", "prediction"] and
      Map.get(event, "event_type") == "anomaly"
  end

  defp publish_edge_anomaly_verdict(event, metadata, opts) do
    # Use the central series key for seasonal joins even though edge verdicts
    # have a separate subject. Keep the producer hint as a fallback.
    hint = get_in(event, ["anomaly", "series_key"])
    series_key = canonical_series_key(Map.get(event, "source_identity"), metadata) || hint

    event = rekey_anomaly_verdict(event, series_key)
    subject = CausalPredictionSubject.edge(series_key)
    publish_or_report("anomaly_verdict", subject, TelemetryFields.encode!(event), metadata, opts)
  end

  defp canonical_series_key(source_identity, metadata) when is_map(source_identity) do
    SeriesKey.from_source_identity(source_identity, partition_id: metadata.partition_id)
  end

  defp canonical_series_key(_source_identity, _metadata), do: nil

  # Stamp the canonical key onto the persisted verdict so AnalyticsSignals stores it
  # under the same series_key edge-derived consumers use (and the producer hint becomes dead
  # debug metadata). Only rewrites blocks that already exist.
  defp rekey_anomaly_verdict(event, series_key) when is_binary(series_key) do
    event
    |> put_nested_series_key("anomaly", series_key)
    |> put_nested_series_key("source_identity", series_key)
  end

  defp rekey_anomaly_verdict(event, _series_key), do: event

  defp put_nested_series_key(event, key, series_key) do
    case Map.get(event, key) do
      %{} = nested -> Map.put(event, key, Map.put(nested, "series_key", series_key))
      _ -> event
    end
  end

  # REC10 (fj #3788): the events-vs-metrics plane is selected from the producer's
  # `payload_kind`, which is untrusted. Without this guard, a metric body a plugin
  # mislabels as an OCSF event would be published verbatim onto the events stream
  # (and only the Rust writer would catch it).
  # Reject it at the source: a real OCSF event always carries `class_uid` and never
  # carries metric-only fields (`temporality`/`points`/`serviceradar.metric.*`).
  defp ensure_ocsf_shape(event, metadata) when is_map(event) do
    cond do
      metric_shaped_payload?(event) ->
        drop_misbucketed_metric(metadata, :metric_fields_present)

      not Map.has_key?(event, "class_uid") ->
        drop_misbucketed_metric(metadata, :missing_class_uid)

      true ->
        :ok
    end
  end

  defp ensure_ocsf_shape(_event, _metadata), do: :ok

  defp metric_shaped_payload?(event) do
    schema_metric? =
      case Map.get(event, "schema") do
        schema when is_binary(schema) -> String.starts_with?(schema, "serviceradar.metric")
        _ -> false
      end

    schema_metric? or Map.has_key?(event, "temporality") or Map.has_key?(event, "points")
  end

  defp drop_misbucketed_metric(metadata, reason) do
    :telemetry.execute(
      [:serviceradar, :status_handler, :ocsf, :misbucketed],
      %{count: 1},
      %{
        reason: reason,
        producer_id: metadata.producer_id,
        partition_id: metadata.partition_id
      }
    )

    Logger.warning(
      "StatusHandler: dropped a non-OCSF payload tagged as an OCSF event (mis-bucketed metric)",
      reason: reason,
      producer_type: metadata.producer_type,
      producer_id: metadata.producer_id,
      partition_id: metadata.partition_id,
      agent_id: metadata.agent_id
    )

    {:drop, :misbucketed_metric}
  end

  defp publish_otel_log_telemetry_record(
         %TelemetryRecord{payload: payload} = record,
         batch,
         metadata,
         opts
       ) do
    with {:ok, log} <- TelemetryFields.decode(payload),
         {:ok, enriched} <- TelemetryMetadata.enrich_otel_log(log, record, batch, metadata),
         {:ok, request} <- TelemetryLog.encode(enriched, record) do
      publish_or_report("OTEL log", otel_log_subject(metadata), request, metadata, opts)
    else
      {:error, reason} ->
        log_package_telemetry_publish_failure("OTEL log", reason, metadata)
    end
  end

  defp publish_or_report(signal_type, subject, payload, metadata, opts) do
    case publish(subject, payload, metadata, opts) do
      :ok ->
        :ok

      {:error, reason} ->
        log_package_telemetry_publish_failure(signal_type, reason, metadata)
        maybe_return_transport_error(reason, opts)
    end
  end

  defp maybe_return_transport_error(reason, opts) do
    if Keyword.get(opts, :return_transport_errors, false) do
      {:error, reason}
    else
      :ok
    end
  end

  defp log_package_telemetry_publish_failure(signal_type, reason, metadata) do
    Logger.warning(
      "StatusHandler: failed to publish package #{signal_type} telemetry",
      reason: inspect(reason),
      producer_type: metadata.producer_type,
      producer_id: metadata.producer_id,
      partition_id: metadata.partition_id,
      agent_id: metadata.agent_id
    )
  end

  defp ocsf_record?(%TelemetryRecord{payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT}), do: true
  defp ocsf_record?(%TelemetryRecord{payload_kind: 1}), do: true

  defp ocsf_record?(_), do: false

  defp otel_log_record?(%TelemetryRecord{payload_kind: :TELEMETRY_PAYLOAD_KIND_OTEL_LOG}),
    do: true

  defp otel_log_record?(%TelemetryRecord{payload_kind: 2}), do: true

  defp otel_log_record?(_), do: false

  # The Rust PowerDNS transform accepts DNS Activity (class 4003) only.
  # Plugins and other add-on events share a dedicated binary events subject.
  defp ocsf_subject(%{producer_type: :plugin}, _event), do: @collector_ocsf_subject

  defp ocsf_subject(_metadata, event) do
    if dns_activity?(event), do: @addon_ocsf_subject, else: @collector_ocsf_subject
  end

  defp dns_activity?(%{"class_uid" => class_uid}) do
    case class_uid do
      value when is_integer(value) ->
        value == OCSF.class_dns_activity()

      value when is_binary(value) ->
        String.trim(value) == Integer.to_string(OCSF.class_dns_activity())

      _ ->
        false
    end
  end

  defp dns_activity?(_event), do: false

  defp otel_log_subject(%{producer_type: :plugin}), do: @plugin_otel_log_subject
  defp otel_log_subject(_metadata), do: @addon_otel_log_subject

  defp publish(subject, payload, metadata, opts) do
    config = Application.get_env(:serviceradar_core, ServiceRadar.StatusHandler, [])

    case Keyword.get(config, :addon_telemetry_publisher) do
      nil ->
        msg_id = if derive = opts[:msg_id_for], do: derive.(opts[:index])

        JetStreamPublish.publish(
          subject,
          payload,
          [msg_id: msg_id, headers: attested_headers(metadata)] ++ Keyword.take(opts, [:request])
        )

      {mod, fun, args} ->
        apply(mod, fun, [subject, payload | args])

      fun when is_function(fun, 2) ->
        fun.(subject, payload)
    end
  end

  defp attested_headers(metadata) do
    []
    |> maybe_header("Sr-Agent-Id", metadata[:agent_id])
    |> maybe_header("Sr-Partition", metadata[:partition_id])
    |> maybe_header("Sr-Ingest-Identity", ingest_identity(metadata[:agent_id]))
  end

  defp ingest_identity(agent_id) when is_binary(agent_id) and agent_id != "",
    do: "agent:" <> agent_id

  defp ingest_identity(_agent_id), do: nil

  defp maybe_header(headers, name, value) when is_binary(value) and value != "",
    do: headers ++ [{name, value}]

  defp maybe_header(headers, _name, _value), do: headers

  defp byte_size_or_nil(value) when is_binary(value), do: byte_size(value)
  defp byte_size_or_nil(_), do: nil
end
