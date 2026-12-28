defmodule ServiceRadar.WebRTC.RelayMonitor.AlertsDbTest do
  @moduledoc """
  Checks the Rust writer's stored relay metrics and candidates, then feeds the stored
  samples to Core's durable evaluator. Candidate transport and consumption are separate
  work in #6322.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Observability.StatefulAlertEngine
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Repo
  alias ServiceRadar.TelemetryWriter.SnapshotPublisher
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.TelemetryRows
  alias ServiceRadar.WebRTC.RelayMonitor
  alias ServiceRadar.WebRTC.RelayMonitor.AlertRules
  alias ServiceRadar.WebRTC.RelayMonitor.Samples

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "three silent intervals open an incident, and leaving service closes it" do
    actor = SystemActor.system(:test)
    rule = Enum.find(AlertRules.templates(), &(&1.name == "webrtc_relay_health_unknown"))

    %{id: rule_id} =
      StatefulAlertRule |> Ash.Changeset.for_create(:create, rule, actor: actor) |> Ash.create!()

    snapshot =
      SnapshotPublisher.encode_rule_set_snapshot(%{
        revision: 1,
        metric_rules: [Map.merge(rule, %{rule_id: rule_id, rule_revision: 1})]
      })

    address = "relay-#{System.unique_integer([:positive])}.example.com"
    relay = %{address: address, pod: address}
    start = DateTime.utc_now()

    publish = fn interval, samples ->
      time = DateTime.shift(start, second: 30 * interval)
      body = samples.(time)
      expected = if interval <= 3, do: 1, else: 0

      assert {:ok, [{^rule_id, at, ^expected}]} =
               TelemetryRows.publish_with_rules(
                 "METRICS",
                 RelayMonitor.subject(),
                 body,
                 [],
                 snapshot
               )

      assert DateTime.compare(time, at) == :eq
      row = health_sample!(address, time)
      assert row.value == expected
      :ok = StatefulAlertEngine.evaluate_metrics([row])
      TestSupport.complete_alert_effects!()
    end

    incidents = fn ->
      Alert
      |> Ash.Query.for_read(:active, %{}, actor: actor)
      |> Ash.read!()
      |> Page.unwrap!()
      |> Enum.filter(&(&1.metadata["incident_group_values"] == %{"relay_address" => address}))
    end

    for interval <- 1..2, do: publish.(interval, &Samples.unknown(relay, "timeout", &1))
    assert incidents.() == []

    publish.(3, &Samples.unknown(relay, "timeout", &1))
    assert [%{title: "TURN relay health unknown"}] = incidents.()
    assert {:ok, open} = AlertRules.relays_with_open_incidents()
    assert address in open

    for interval <- 4..14, do: publish.(interval, &Samples.retired(relay, &1))
    assert incidents.() == []
    assert {:ok, open} = AlertRules.relays_with_open_incidents()
    refute address in open
  end

  defp health_sample!(address, time) do
    %{rows: [[gateway_id, series_key, value, tags, metadata]]} =
      Repo.query!(
        """
        SELECT gateway_id, series_key, value, tags, metadata
        FROM platform.timeseries_metrics
        WHERE metric_name = $1 AND metric_type = $2 AND timestamp = $3
          AND tags->>'relay_address' = $4
        """,
        [Samples.metric_name("health_unknown"), Samples.metric_type(), time, address]
      )

    %{
      timestamp: time,
      gateway_id: gateway_id,
      series_key: series_key,
      metric_type: Samples.metric_type(),
      metric_name: Samples.metric_name("health_unknown"),
      value: value,
      tags: tags,
      metadata: metadata
    }
  end
end
