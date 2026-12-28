defmodule ServiceRadar.EventWriter.PublishedSubjectsTest do
  @moduledoc """
  Every subject core publishes stored telemetry on is captured by a stream EventWriter
  configures. A subject without one fails each publish and then each retry job, and the
  records never arrive.
  """
  use ExUnit.Case, async: true

  alias ServiceRadar.AgentCommands.AdhocScanResultHandler
  alias ServiceRadar.Events.InternalLogPublisher
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.Events.SignalPublisher
  alias ServiceRadar.EventWriter.Processors
  alias ServiceRadar.FlowAttribution.Observations
  alias ServiceRadar.FlowAttribution.PassMetrics
  alias ServiceRadar.Inventory.Availability.History
  alias ServiceRadar.Observability.MtrResultPublisher
  alias ServiceRadar.TestSupport.InlineEventWriterPublisher
  alias ServiceRadar.WebRTC.RelayMonitor

  @moduletag :db_free

  test "core publishes on subjects an EventWriter stream captures" do
    test = self()

    capture = fn subject, _body, _opts ->
      send(test, {:published, subject})
      :ok
    end

    :ok = InternalLogPublisher.publish("audit", %{}, durable_publish: capture)
    assert_received {:published, log_subject}

    :ok =
      AdhocScanResultHandler.publish_rows(
        %{"scan_run_id" => "synthetic-run", "results" => [%{"host" => "192.0.2.10"}]},
        %{},
        publish: capture
      )

    assert_received {:published, scan_subject}

    for {subject, stream_name} <- [
          {OcsfEventPublisher.subject(:jobs), "EVENTS"},
          {log_subject, "LOGS"},
          {scan_subject, "SCAN_RESULTS"},
          # The one tree SignalPublisher accepts, whatever the last token is.
          {"signals.analytics.inventory.synthetic", "ANALYTICS_INVENTORY"},
          {History.subject(), "AVAILABILITY_TRANSITIONS"},
          {MtrResultPublisher.subject(), "MTR_RESULTS"},
          {PassMetrics.subject(), "METRICS"},
          {RelayMonitor.subject(), "METRICS"},
          {Observations.subject(), "FLOW_ATTRIBUTION_OBSERVATIONS"}
        ] do
      assert {subject, InlineEventWriterPublisher.stream_name_for(subject)} ==
               {subject, {:ok, stream_name}}
    end
  end

  test "a signal outside the captured tree is refused where it is published" do
    assert_raise FunctionClauseError, fn ->
      SignalPublisher.publish("signals.analytics.unstored.example", %{})
    end
  end
end
