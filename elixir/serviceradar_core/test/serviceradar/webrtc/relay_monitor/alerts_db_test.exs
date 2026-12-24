defmodule ServiceRadar.WebRTC.RelayMonitor.AlertsDbTest do
  @moduledoc """
  The way from a relay's samples to an alert: the metrics stream processor, the durable
  alert evaluation and the stored incident.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.TestSupport
  alias ServiceRadar.TestSupport.InlineEventWriterPublisher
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
    StatefulAlertRule |> Ash.Changeset.for_create(:create, rule, actor: actor) |> Ash.create!()

    address = "relay-#{System.unique_integer([:positive])}.example.com"
    relay = %{address: address, pod: address}
    start = DateTime.utc_now()

    publish = fn interval, samples ->
      body = samples.(DateTime.shift(start, second: 30 * interval))
      :ok = InlineEventWriterPublisher.publish(RelayMonitor.subject(), body, [])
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
end
