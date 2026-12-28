defmodule ServiceRadar.Edge.DirectLeafScopeTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.DirectLeafScope

  test "derives bounded OTEL publish and request scopes" do
    assert {:ok, scope} =
             DirectLeafScope.build(%{
               "nats" => %{
                 "subject" => "events.otlp",
                 "logs_subject" => "logs.otel",
                 "stream" => "events"
               }
             })

    assert scope["publish"] == [
             "events.otlp.traces.>",
             "events.otlp.metrics.>",
             "logs.otel",
             "$JS.API.STREAM.INFO.events",
             "$JS.API.STREAM.CREATE.events",
             "$JS.API.STREAM.UPDATE.events"
           ]

    assert scope["subscribe"] == ["_INBOX.>", "$JS.ACK.events.>"]

    assert DirectLeafScope.subject_within_scope?(
             "events.otlp.metrics.derived",
             "events.otlp.metrics.>"
           )

    refute DirectLeafScope.subject_within_scope?("events.other.secret", "events.otlp.metrics.>")
  end

  test "uses the configured base subject for the derived logs subject" do
    for {prefix, expected} <- [
          {"otel", "logs.otel"},
          {"events.otlp", "events.otlp.logs"},
          {"edge.telemetry", "edge.telemetry.logs"}
        ] do
      assert {:ok, scope} = DirectLeafScope.build(%{"nats" => %{"subject" => prefix}})
      assert Enum.at(scope["publish"], 2) == expected
    end
  end

  test "rejects wildcard, reserved, and malformed subjects" do
    for subject <- ["events.>", "$JS.API.>", "events.*", "events..otlp", "events otlp"] do
      assert {:error, :invalid_subject_scope} =
               DirectLeafScope.build(%{"nats" => %{"subject" => subject}})
    end
  end

  test "keeps dedicated events consumers separate from collector routes" do
    for name <- ~w(otel.metrics.raw otel.traces.raw pdns.ocsf falco.logs pdns.ocsf.v1.b017.example
                   falco.logs.v1.b127.example rum.beacons.example availability.transitions.example
                   bmp.events.example bmp.events.v1.b017.example siem.events.example events.analytics.inventory.lifecycle
                   events.analytics.prediction.transition events.flow.attribution events.ocsf.processed
                   events.v1.b017.analytics.inventory.lifecycle events.v1.b127.flow.attribution) do
      assert {:error, :invalid_subject_scope} = DirectLeafScope.subjects("otel", name)
    end

    for prefix <-
          ~w(otel.metrics otel.traces rum.beacons availability.transitions bmp.events siem.events) do
      assert {:error, :invalid_subject_scope} = DirectLeafScope.subjects(prefix, "logs.example")
    end

    assert {:ok, "otel", "logs.otel"} = DirectLeafScope.subjects("otel", nil)
    assert {:ok, _, "events.otlp.metrics"} = DirectLeafScope.subjects(nil, "events.otlp.metrics")
  end

  test "only admits routable OTLP subjects and hub-sourced streams" do
    for name <-
          ~w(metrics.custom traps.snmp.v1.example arancini.updates.example logs.normalized.foo logs.v1.b127.normalized.foo logs.v1.b128.example events.v1.b999.example) do
      for key <- ~w(subject logs_subject) do
        assert {:error, :invalid_subject_scope} =
                 DirectLeafScope.build(%{"nats" => %{key => name}})
      end
    end

    for name <- ~w(logs.v1.b000.example logs.v1.b127.example) do
      assert {:ok, scope} = DirectLeafScope.build(%{nats: %{logs_subject: name}})
      assert name in scope["publish"]
    end

    assert {:error, :invalid_subject_scope} =
             DirectLeafScope.build(%{nats: %{stream: "edge_events"}})

    assert {:error, :invalid_subject_scope} =
             DirectLeafScope.build(%{"nats" => %{"stream" => "events.>"}})
  end
end
