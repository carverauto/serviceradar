defmodule ServiceRadar.EventWriter.InternalEventsExcludedTest do
  @moduledoc """
  Verifies that EventWriter default streams exclude internal health subjects.

  This test confirms that:
  1. EventWriter default streams only include external ingestion subjects
  2. Internal health event subjects are NOT in the subscription list
  """

  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Config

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
                 ~r/(events|logs|otel|netflow|scans|sweep|telemetry|metrics|analytics|falco|trivy|bmp|arancini|siem|pdns|flow|flows|inventory|mtr|rum\.beacons|availability\.transitions|vulnerability\.assessment\.transitions|exposure\.dimensions)/,
               "Stream #{stream.name} has subject #{stream.subject} which may not be for external data"
      end
    end

    test "snapshot and delivery-recovery subjects use the recovery stream" do
      stream = Enum.find(Config.default_streams(), &(&1.name == "EXPOSURE_RECOVERY"))
      assert stream.subject == "exposure.>"

      snapshot = "exposure.snapshots.7.facts"
      recovery = "exposure.delivery.recovery.3.6b8c1b3e-1b2a-4c5d-9e0f-123456789abc"

      for subject <- [snapshot, recovery] do
        assert nats_filter_admits?(stream.subject, subject),
               "#{stream.subject} does not admit #{subject}"
      end
    end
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
