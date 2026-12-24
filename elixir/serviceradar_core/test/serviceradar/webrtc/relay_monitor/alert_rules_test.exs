defmodule ServiceRadar.WebRTC.RelayMonitor.AlertRulesTest do
  @moduledoc "The built-in rules against the samples the monitor really publishes."

  # Changes the application configuration.
  use ExUnit.Case, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Cluster.CoordinatorChildren
  alias ServiceRadar.Observability.MetricEnvelope
  alias ServiceRadar.Observability.RuleSeeder
  alias ServiceRadar.Observability.StatefulAlertEngine.MetricCondition
  alias ServiceRadar.Observability.StatefulAlertEngine.Record
  alias ServiceRadar.Observability.StatefulAlertEngine.RuleMatcher
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.TestSupport.RelayStatusFixtures
  alias ServiceRadar.WebRTC.RelayMonitor
  alias ServiceRadar.WebRTC.RelayMonitor.AlertRules
  alias ServiceRadar.WebRTC.RelayMonitor.Config
  alias ServiceRadar.WebRTC.RelayMonitor.Document
  alias ServiceRadar.WebRTC.RelayMonitor.Samples

  @moduletag :db_free

  @relay %{address: "192.0.2.10", pod: "relay-a"}
  @now ~U[2026-12-01 09:00:00Z]

  defp parse(changes) do
    {:ok, document} =
      changes |> RelayStatusFixtures.document() |> Jason.encode!() |> Document.parse()

    document
  end

  # The samples of a relay whose counters were all zero at the last collection.
  defp samples(changes) do
    before = Samples.baseline(parse(%{}), DateTime.shift(@now, second: -30), nil)
    Samples.answered(@relay, parse(changes), before, @now)
  end

  # {incident key, message} of every sample that violates the rule.
  defp violations(rule_name, body) do
    rule = Enum.find(AlertRules.templates(), &(&1.name == rule_name))
    {:ok, rows} = MetricEnvelope.decode_rows(body)

    for row <- rows,
        RuleMatcher.rule_matches_metric?(row, rule),
        match?({true, _details}, MetricCondition.metric_condition_result(row, rule.match)) do
      {:ok, key, _values} = Record.build_group(rule.group_by, row)
      {key, Record.render_template(rule.event["message"], row)}
    end
  end

  test "drops above 1% name the relay, the share and the socket class" do
    lossy =
      samples(%{
        ["relay_udp", "packets_in"] => 965,
        ["relay_udp", "receive_drops"] => 35,
        ["client_udp", "packets_in"] => 990,
        ["client_udp", "receive_drops"] => 10
      })

    assert violations("webrtc_relay_receive_drops", lossy) == [
             {"relay_address=192.0.2.10|socket_class=relay_udp",
              "TURN relay relay-a (192.0.2.10) dropped 3.50% of the datagrams received on its relay_udp sockets"}
           ]
  end

  test "more than 80% of the relay ports in use is a violation" do
    assert violations("webrtc_relay_ports_in_use", samples(%{["relay_ports", "in_use"] => 80})) ==
             []

    assert violations("webrtc_relay_ports_in_use", samples(%{["relay_ports", "in_use"] => 81})) ==
             [
               {"relay_address=192.0.2.10",
                "TURN relay relay-a (192.0.2.10) has 81 of 100 relay ports in use"}
             ]
  end

  test "unknown health is a violation; an answer and leaving service are not" do
    assert violations("webrtc_relay_health_unknown", Samples.unknown(@relay, "timeout", @now)) ==
             [
               {"relay_address=192.0.2.10",
                "The health of TURN relay relay-a (192.0.2.10) is unknown: timeout"}
             ]

    assert violations("webrtc_relay_health_unknown", samples(%{})) == []

    for rule <- AlertRules.templates() do
      assert violations(rule.name, Samples.retired(@relay, @now)) == []
    end
  end

  test "the monitor and its rules exist only where a relay is configured" do
    names = fn rules -> MapSet.new(rules, & &1.name) end
    relay_rules = names.(AlertRules.templates())
    previous = Application.get_env(:serviceradar_core, RelayMonitor)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_core, RelayMonitor, previous),
        else: Application.delete_env(:serviceradar_core, RelayMonitor)
    end)

    Application.put_env(:serviceradar_core, RelayMonitor, Config.load!(nil))
    refute RelayMonitor in CoordinatorChildren.children()
    assert MapSet.disjoint?(relay_rules, names.(RuleSeeder.stateful_rules()))

    Application.put_env(:serviceradar_core, RelayMonitor, Config.load!("relays.example.com:9478"))
    assert RelayMonitor in CoordinatorChildren.children()
    assert MapSet.subset?(relay_rules, names.(RuleSeeder.stateful_rules()))
  end

  test "the seeder can store the rules" do
    actor = SystemActor.system(:rule_seeder)

    for rule <- AlertRules.templates() do
      changeset = Ash.Changeset.for_create(StatefulAlertRule, :create, rule, actor: actor)
      assert {rule.name, changeset.errors} == {rule.name, []}
      assert RuleMatcher.unknown_match_keys(rule.match) == []
    end
  end

  test "a malformed status address stops the boot" do
    assert Config.load!("relays.example.com:9478") == [
             target: %{host: "relays.example.com", port: 9478}
           ]

    for address <- [
          "relays.example.com",
          "relays.example.com:0",
          "http://relays.example.com:9478"
        ] do
      assert_raise ArgumentError, fn -> Config.load!(address) end
    end
  end
end
