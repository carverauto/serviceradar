defmodule ServiceRadar.EventWriter.Config.Subscriptions do
  @moduledoc false

  alias ServiceRadar.EventWriter.Config.Flows
  alias ServiceRadar.EventWriter.Config.Options
  alias ServiceRadar.EventWriter.Config.Streams
  alias ServiceRadar.EventWriter.Config.Validation
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals

  @doc """
  Returns the default stream configurations.

  Subjects are unprefixed in single-deployment deployments.
  """
  def default_streams, do: streams(:default)

  def runtime_streams(profile) when profile in [:core, :release], do: streams(profile)

  defp streams(profile) do
    [
      # The shared `events` stream is owned by the otel log-collector when it
      # runs. Its bounded discard-old fallback shape (SERVICERADAR_JS_EVENTS_
      # FALLBACK_*, 24h) is applied by apply_jetstream_sizes/2 to every consumer
      # of `events`; EventWriter reconciles it only while it holds the claim.
      %{
        name: "EVENTS",
        stream_name: "events",
        subject: "events.>",
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "PDNS_OCSF",
        stream_name: "events",
        subject: "pdns.ocsf",
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "FALCO",
        stream_name: "events",
        subject: "falco.logs",
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "TRIVY",
        stream_name: "trivy_reports",
        subject: "trivy.report.>",
        processor: ServiceRadar.EventWriter.Processors.TrivyReports,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "K8S_INVENTORY",
        stream_name: "k8s_inventory",
        # Must overlap stream subjects from k8s-inventory publisher
        # (inventory.k8s.public_endpoints[+.>] — not the broader inventory.k8s.>).
        subject: "inventory.k8s.public_endpoints",
        processor: ServiceRadar.EventWriter.Processors.K8sPublicEndpoints,
        # Full-cluster snapshots; process one message at a time.
        batch_size: 1,
        batch_timeout: 2_000,
        stream_retention: "limits",
        stream_storage: "file",
        stream_discard: "old",
        stream_max_bytes: 1_073_741_824,
        stream_max_age: 86_400_000_000_000
      },
      Streams.k8s_nodes_stream(),
      %{
        name: "OTEL_METRICS",
        stream_name: "events",
        subject: "otel.metrics.>",
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "OTEL_TRACES",
        stream_name: "events",
        subject: "otel.traces.>",
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "LOGS",
        stream_name: "events",
        subject: "logs.>",
        processor: ServiceRadar.EventWriter.Processors.Logs,
        batch_size: 100,
        batch_timeout: 1_000
      },
      metrics(profile),
      Streams.scan_results_stream(),
      Streams.mtr_results_stream(),
      Streams.mqtt_events_stream(),
      Streams.availability_transitions_stream(),
      Streams.rum_beacons_stream(),
      Streams.exposure_transitions_stream(),
      Streams.exposure_dimensions_stream(),
      Streams.exposure_snapshots_stream(),
      %{
        name: "BMP_CAUSAL",
        stream_name: "events",
        subject: "bmp.events.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "ARANCINI_CAUSAL",
        stream_name: "ARANCINI_CAUSAL",
        subject: "arancini.updates.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "ARANCINI_PEERS",
        stream_name: "ARANCINI_CAUSAL",
        subject: "arancini.peers.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "ARANCINI_ROUTERS",
        stream_name: "ARANCINI_CAUSAL",
        subject: "arancini.routers.>",
        batch_size: 100,
        batch_timeout: 1_000
      },
      %{
        name: "SIEM_CAUSAL",
        stream_name: "events",
        subject: "siem.events.>",
        processor: AnalyticsSignals,
        batch_size: 100,
        batch_timeout: 1_000
      },
      Streams.analytics_predictions_stream(),
      Streams.analytics_inventory_stream(),
      Streams.edge_record_stream(),
      Streams.edge_record_audit_stream(),
      Streams.edge_record_security_quarantine_stream()
      | edge_retention_streams(profile)
    ]
  end

  # The two boot configurations and library defaults have distinct delivery
  # limits. Preserve the order used by each entry point when starting workers.
  defp edge_retention_streams(:default),
    do: [Streams.edge_record_dead_letter_stream(), Streams.edge_record_recovery_stream()]

  defp edge_retention_streams(_profile),
    do: [Streams.edge_record_recovery_stream(), Streams.edge_record_dead_letter_stream()]

  defp metrics(profile) do
    base = %{
      name: "METRICS",
      stream_name: "metrics",
      subject: "metrics.>",
      batch_size: 500,
      batch_timeout: 500,
      stream_retention: "limits",
      stream_storage: "file",
      stream_discard: "old",
      stream_replicas: 3,
      stream_max_bytes: 1_073_741_824,
      stream_max_age: 1_800_000_000_000
    }

    Map.merge(base, metrics_delivery(profile))
  end

  defp metrics_delivery(:core), do: %{consumer_pull_batch_size: 4, consumer_max_deliver: 5}
  defp metrics_delivery(:release), do: %{consumer_pull_batch_size: 4, consumer_max_deliver: -1}

  defp metrics_delivery(:default) do
    %{
      # Suppress exact redeliveries within two minutes using Nats-Msg-Id.
      stream_duplicate_window: 120_000_000_000,
      consumer_pull_batch_size: 64,
      consumer_max_deliver: 5
    }
  end

  defp load_streams(config) do
    streams =
      case Keyword.get(config, :streams) do
        nil -> default_streams()
        streams when is_list(streams) -> streams
      end

    # Apply the same subject guards as EXTRA env so custom :streams cannot
    # reintroduce wildcards or host-slice no-op consumers.
    Enum.each(streams, &Validation.assert_valid_event_writer_stream_subject!/1)
    streams
  end

  def tune_events_consumer(%{name: "EVENTS"} = stream) do
    overrides = [
      consumer_pull_batch_size: "EVENT_WRITER_EVENTS_PULL_BATCH_SIZE",
      consumer_max_ack_pending: "EVENT_WRITER_EVENTS_MAX_ACK_PENDING"
    ]

    Enum.reduce(overrides, stream, fn {key, env}, acc ->
      case Options.load_positive_int(env, nil, nil) do
        nil -> acc
        size -> Map.put(acc, key, size)
      end
    end)
  end

  def tune_events_consumer(stream), do: stream

  def load_non_flow_streams(config) do
    config
    |> load_streams()
    |> Enum.reject(&Flows.flow_stream?/1)
    |> Enum.reject(
      &(Map.get(&1, :name) in ["EXPOSURE_TRANSITIONS", "EXPOSURE_DIMENSIONS", "EXPOSURE_RECOVERY"] and
          not ServiceRadar.Analytics.StarRocks.Destination.enabled?())
    )
    |> Enum.reject(&(Map.get(&1, :name) == "MQTT_EVENTS" and not Streams.mqtt_events_enabled?()))
  end

  def load_flow_streams(config) do
    base =
      case Keyword.get(config, :flow_streams) do
        streams when is_list(streams) and streams != [] ->
          streams

        _ ->
          from_main =
            config
            |> load_streams()
            |> Enum.filter(&Flows.flow_stream?/1)

          if from_main == [], do: Flows.default_flow_streams(), else: from_main
      end

    Enum.each(base, &Validation.assert_valid_flow_pipeline_subject!/1)
    base ++ Flows.extra_live_flow_streams(base) ++ [Flows.attribution_observations_stream()]
  end
end
