defmodule ServiceRadar.EventWriter.InternalEventsExcludedTest do
  @moduledoc """
  Verifies that internal health events are NOT routed through NATS.

  This test confirms that:
  1. EventWriter default streams only include external ingestion subjects
  2. Internal health event subjects are NOT in the subscription list
  3. HealthTracker writes directly to CNPG without NATS

  Satisfies task 4.2 from the remove-nats-internal-events proposal.
  """

  use ExUnit.Case, async: true

  alias Broadway.Message
  alias ServiceRadar.EventWriter.Config
  alias ServiceRadar.EventWriter.Pipeline
  alias ServiceRadar.EventWriter.Processors.ExposureDimensions
  alias ServiceRadar.EventWriter.Processors.ExposureSnapshots
  alias ServiceRadar.EventWriter.Processors.ExposureTransitions

  describe "EventWriter stream configuration" do
    test "default streams include only external ingestion subjects" do
      streams = Config.default_streams()

      # Verify we have the expected external streams
      stream_names = Enum.map(streams, & &1.name)

      assert "EVENTS" in stream_names or "EVENTS_LEGACY" in stream_names
      assert "OTEL_METRICS" in stream_names or "OTEL_METRICS_LEGACY" in stream_names
      assert "OTEL_TRACES" in stream_names or "OTEL_TRACES_LEGACY" in stream_names
      assert "METRICS" in stream_names
    end

    test "default streams do NOT include internal health subjects" do
      streams = Config.default_streams()
      subjects = Enum.map(streams, & &1.subject)

      # These patterns would match internal health events if they were routed through NATS
      internal_patterns = [
        "*.health.>",
        "health.>",
        "*.internal.>",
        "internal.>",
        "*.health_events.>",
        "health_events.>",
        "*.state_changes.>",
        "state_changes.>"
      ]

      for subject <- subjects do
        refute subject in internal_patterns,
               "EventWriter should not subscribe to internal health subject: #{subject}"
      end
    end

    test "webhook ingestion consumes only the webhook relay version" do
      stream = Enum.find(Config.default_streams(), &(&1.name == "WEBHOOK_RECORDS"))
      assert stream.subject == "addons.records.webhook.v1"
      assert stream.processor == ServiceRadar.EventWriter.Processors.WebhookRecords
    end

    test "stream subjects only match external data patterns" do
      streams = Config.default_streams()

      for stream <- streams, stream.name != "EXPOSURE_RECOVERY" do
        # All subjects should be for external data: events, logs, otel, netflow, etc.
        # NOT for internal health/state changes.
        #
        # `inventory` covers agent-collected inventory snapshots (K8S_INVENTORY publishes
        # inventory.k8s.public_endpoints). That is external observation data pushed in by an
        # agent, not this deployment reporting on itself, so it belongs on JetStream like
        # every other ingestion subject. `mtr` is the same case: agents trace remote targets and
        # core relays the traces for EventWriter to store. `rum.beacons` carries external
        # browser RUM beacons ingested at the OTLP/log-collector gateway. Assessment transitions
        # describe vulnerabilities on monitored devices, and availability transitions the
        # merged availability history of monitored devices. The recovery stream's
        # routing is asserted by the pipeline test below.
        assert stream.subject =~
                 ~r/(^addons\.records\.webhook\.v1$|events|logs|otel|netflow|scans|sweep|telemetry|metrics|analytics|falco|trivy|bmp|arancini|siem|pdns|flow|flows|inventory|mtr|rum\.beacons|availability\.transitions|vulnerability\.assessment\.transitions|exposure\.dimensions)/,
               "Stream #{stream.name} has subject #{stream.subject} which may not be for external data"
      end
    end

    test "snapshot and delivery-recovery subjects use the recovery stream and ExposureSnapshots" do
      stream = Enum.find(Config.default_streams(), &(&1.name == "EXPOSURE_RECOVERY"))
      assert stream.processor == ExposureSnapshots

      snapshot = "exposure.snapshots.7.facts"
      recovery = "exposure.delivery.recovery.3.6b8c1b3e-1b2a-4c5d-9e0f-123456789abc"

      for subject <- [snapshot, recovery] do
        assert nats_filter_admits?(stream.subject, subject),
               "#{stream.subject} does not admit #{subject}"

        assert routed_processor(subject) == ExposureSnapshots
      end

      assert routed_processor("exposure.dimensions.cve") == ExposureDimensions
      assert routed_processor("vulnerability.assessment.transitions.0") == ExposureTransitions
    end
  end

  describe "internal health event flow" do
    @tag :source_analysis
    test "HealthTracker does not depend on NATS modules" do
      # Verify HealthTracker doesn't import or alias NATS-related modules
      # This is a static check to ensure the module design is correct
      tracker_path =
        Path.expand("../../../lib/serviceradar/infrastructure/health_tracker.ex", __DIR__)

      {:ok, tracker_source} = File.read(tracker_path)

      # Should NOT reference NATS publishing modules
      refute tracker_source =~ ~r/alias.*EventPublisher/,
             "HealthTracker should not alias EventPublisher (NATS)"

      refute tracker_source =~ ~r/alias.*EventBatcher/,
             "HealthTracker should not alias EventBatcher (NATS)"

      refute tracker_source =~ ~r/alias.*Jetstream/,
             "HealthTracker should not reference Jetstream"

      refute tracker_source =~ ~r/NATS\.publish/,
             "HealthTracker should not call NATS.publish"

      # SHOULD reference HealthEvent and PubSub (internal, not NATS)
      assert tracker_source =~ ~r/alias.*HealthEvent/,
             "HealthTracker should alias HealthEvent"

      assert tracker_source =~ ~r/alias.*HealthPubSub/,
             "HealthTracker should alias HealthPubSub"
    end

    @tag :source_analysis
    test "HealthPubSub uses Phoenix.PubSub, not NATS" do
      pubsub_path =
        Path.expand("../../../lib/serviceradar/infrastructure/health_pubsub.ex", __DIR__)

      {:ok, pubsub_source} = File.read(pubsub_path)

      # Should use Phoenix.PubSub
      assert pubsub_source =~ ~r/Phoenix\.PubSub\.broadcast/,
             "HealthPubSub should use Phoenix.PubSub.broadcast"

      # Should NOT use NATS
      refute pubsub_source =~ ~r/NATS/,
             "HealthPubSub should not reference NATS"
    end
  end

  defp routed_processor(subject) do
    message = %Message{
      data: "",
      metadata: %{subject: subject},
      acknowledger: {Pipeline, :ack_ref, %{ack_fun: fn _ -> :ok end}}
    }

    %Message{batcher: batcher} = Pipeline.handle_message(:default, message, %{})
    Pipeline.processor_for_batcher(batcher)
  end

  # JetStream filter contract: `*` is one token and `>` is one or more trailing tokens.
  defp nats_filter_admits?(filter, subject) do
    nats_tokens?(String.split(filter, "."), String.split(subject, "."))
  end

  defp nats_tokens?([">"], [_token | _rest]), do: true
  defp nats_tokens?([], []), do: true
  defp nats_tokens?(["*" | filter], [_token | subject]), do: nats_tokens?(filter, subject)
  defp nats_tokens?([token | filter], [token | subject]), do: nats_tokens?(filter, subject)
  defp nats_tokens?(_filter, _subject), do: false
end
