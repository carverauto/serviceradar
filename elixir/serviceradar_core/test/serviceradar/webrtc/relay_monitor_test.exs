defmodule ServiceRadar.WebRTC.RelayMonitorTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Observability.MetricEnvelope
  alias ServiceRadar.TestSupport.RelayStatusFixtures
  alias ServiceRadar.WebRTC.RelayMonitor
  alias ServiceRadar.WebRTC.RelayMonitor.Document

  @moduletag :db_free

  @host "relays.example.com"
  @first "192.0.2.10"
  @second "192.0.2.11"
  @no_timer_ms 3_600_000

  # The world of the monitor: what the name resolves to, what each relay answers, and
  # whether JetStream stores.
  setup do
    world =
      start_supervised!(
        {Agent,
         fn ->
           %{names: {:ok, [@first]}, answers: %{}, stored: :ok, incidents: {:ok, []}, seconds: 0}
         end}
      )

    {:ok, world: world}
  end

  defp set(world, key, value), do: Agent.update(world, &Map.put(&1, key, value))

  defp answer(world, address, changes) do
    {:ok, document} =
      changes |> RelayStatusFixtures.document() |> Jason.encode!() |> Document.parse()

    Agent.update(world, &put_in(&1, [:answers, address], {:ok, document}))
  end

  defp silence(world, address),
    do: Agent.update(world, &put_in(&1, [:answers, address], {:error, "timeout"}))

  defp start_monitor(world) do
    test = self()
    get = fn key -> Agent.get(world, &Map.fetch!(&1, key)) end

    start_supervised!(
      {RelayMonitor,
       name: nil,
       target: %{host: @host, port: 9478},
       initial_delay_ms: @no_timer_ms,
       interval_ms: @no_timer_ms,
       resolve: fn @host -> get.(:names) end,
       fetch: fn address, 9478 -> Map.fetch!(get.(:answers), address) end,
       open_incidents: fn -> get.(:incidents) end,
       now: fn -> DateTime.shift(~U[2026-12-01 09:00:00Z], second: get.(:seconds)) end,
       publish: fn subject, body, opts ->
         send(test, {:published, subject, body, opts[:msg_id]})
         get.(:stored)
       end}
    )
  end

  # Runs one interval and returns what it published: a list of {rows, body, message id}.
  # A row comes from the decoder EventWriter uses.
  defp collect(monitor, world) do
    Agent.update(world, &%{&1 | seconds: &1.seconds + 30})
    send(monitor, :collect)
    _ = :sys.get_state(monitor)
    published([])
  end

  defp published(batches) do
    receive do
      {:published, "metrics.timeseries.webrtc.relay.status", body, id} ->
        {:ok, rows} = MetricEnvelope.decode_rows(body)
        published([{rows, body, id} | batches])
    after
      0 -> Enum.reverse(batches)
    end
  end

  defp rows(batches), do: Enum.flat_map(batches, &elem(&1, 0))

  defp values(rows, name, tags \\ %{}) do
    for row <- rows,
        row.metric_name == "webrtc.relay." <> name,
        Map.take(row.tags, Map.keys(tags)) == tags,
        do: row.value
  end

  @client %{"socket_class" => "client_udp"}

  test "publishes the increase of a counter and the drop share", %{world: world} do
    monitor = start_monitor(world)

    answer(world, @first, %{
      ["client_udp", "packets_in"] => 1_000,
      ["client_udp", "receive_drops"] => 7
    })

    first = monitor |> collect(world) |> rows()
    assert values(first, "allocations") == [6.0]
    assert values(first, "ports_used_percent") == [6.0]
    assert values(first, "health_unknown") == [0.0]
    # Nothing says when the relay counted these.
    assert values(first, "packets_in") == []
    assert values(first, "receive_drop_percent") == []

    answer(world, @first, %{
      ["client_udp", "packets_in"] => 1_900,
      ["client_udp", "denied_in"] => 50,
      ["client_udp", "receive_drops"] => 57
    })

    second = monitor |> collect(world) |> rows()
    assert values(second, "packets_in", @client) == [900.0]
    assert values(second, "receive_drops", @client) == [50.0]
    assert values(second, "receive_drop_percent", @client) == [5.0]
    assert values(second, "receive_drop_percent", %{"socket_class" => "relay_udp"}) == [0.0]

    packets = Enum.find(second, &(&1.metric_name == "webrtc.relay.packets_in"))
    assert packets.is_delta
    assert packets.unit == "packets"
    assert packets.metric_type == "webrtc.relay"
    assert %{"relay_address" => @first, "pod" => "relay-a"} = packets.tags
    assert packets.timestamp == ~U[2026-12-01 09:01:00.000000Z]
  end

  test "a restarted relay counts from zero", %{world: world} do
    monitor = start_monitor(world)
    answer(world, @first, %{["client_udp", "packets_in"] => 1_000})
    collect(monitor, world)

    answer(world, @first, %{
      ["started_at"] => "2026-12-01T09:00:45Z",
      ["client_udp", "packets_in"] => 1_200
    })

    assert monitor |> collect(world) |> rows() |> values("packets_in", @client) == [1_200.0]
  end

  test "a counter that dips without a restart is not counted twice", %{world: world} do
    monitor = start_monitor(world)

    increases =
      for drops <- [40, 0, 42] do
        answer(world, @first, %{["client_udp", "receive_drops"] => drops})
        monitor |> collect(world) |> rows() |> values("receive_drops", @client)
      end

    assert increases == [[], [0.0], [2.0]]
  end

  test "a relay that does not answer has unknown health and no figures", %{world: world} do
    set(world, :names, {:ok, [@first, @second]})
    answer(world, @first, %{})
    answer(world, @second, %{["instance"] => "relay-b"})
    monitor = start_monitor(world)
    collect(monitor, world)

    silence(world, @second)

    {batches, log} = with_log(fn -> collect(monitor, world) end)
    assert log =~ "relay-b (192.0.2.11) does not report its status: timeout"

    assert batches |> rows() |> values("health_unknown", %{"pod" => "relay-a"}) == [0.0]

    assert [%{metric_name: "webrtc.relay.health_unknown", value: 1.0} = row] =
             Enum.filter(rows(batches), &(&1.tags["pod"] == "relay-b"))

    assert row.metadata["unknown_reason"] == "timeout"
  end

  test "a batch that was not stored is sent again, and the next covers the gap", %{world: world} do
    monitor = start_monitor(world)
    answer(world, @first, %{["client_udp", "packets_in"] => 100})
    collect(monitor, world)

    set(world, :stored, {:error, :timeout})
    answer(world, @first, %{["client_udp", "packets_in"] => 150})
    assert [{_rows, body, id}] = collect(monitor, world)

    answer(world, @first, %{["client_udp", "packets_in"] => 180})
    assert [{_rows, ^body, ^id}] = collect(monitor, world)

    set(world, :stored, :ok)
    assert [{_rows, ^body, ^id}, {rows, _body, next_id}] = collect(monitor, world)
    assert next_id != id
    assert values(rows, "packets_in", @client) == [30.0]
  end

  test "a name that resolves to nothing is itself of unknown health", %{world: world} do
    set(world, :names, {:error, :nxdomain})
    monitor = start_monitor(world)

    {batches, _log} = with_log(fn -> collect(monitor, world) end)
    assert [%{value: 1.0, tags: %{"relay_address" => @host}}] = rows(batches)

    set(world, :names, {:ok, [@first]})
    answer(world, @first, %{})
    rows = monitor |> collect(world) |> rows()
    assert values(rows, "health_unknown", %{"relay_address" => @host}) == [0.0]
    assert values(rows, "health_unknown", %{"relay_address" => @first}) == [0.0]
  end

  test "relays in service are asked at their last address while DNS fails", %{world: world} do
    answer(world, @first, %{})
    monitor = start_monitor(world)
    collect(monitor, world)

    set(world, :names, {:error, :try_again})
    rows = monitor |> collect(world) |> rows()
    assert values(rows, "health_unknown") == [0.0]
    assert values(rows, "allocations") == [6.0]
  end

  test "a relay that left service gets closing samples longer than a rule window, then none",
       %{world: world} do
    answer(world, @first, %{})
    answer(world, @second, %{["instance"] => "relay-b"})
    monitor = start_monitor(world)
    collect(monitor, world)

    set(world, :names, {:ok, [@second]})

    closing =
      for _interval <- 1..12 do
        rows = monitor |> collect(world) |> rows()
        assert values(rows, "allocations", %{"pod" => "relay-b"}) == [6.0]
        for row <- rows, row.tags["pod"] == "relay-a", do: {row.metric_name, row.value}
      end

    assert {sent, [[]]} = Enum.split(closing, 11)

    for samples <- sent do
      assert Enum.sort(samples) == [
               {"webrtc.relay.health_unknown", 0.0},
               {"webrtc.relay.ports_used_percent", 0.0},
               {"webrtc.relay.receive_drop_percent", 0.0},
               {"webrtc.relay.receive_drop_percent", 0.0}
             ]
    end
  end

  test "a new coordinator closes the incidents of relays that are gone", %{world: world} do
    answer(world, @first, %{})
    set(world, :incidents, {:error, :database_unavailable})
    monitor = start_monitor(world)

    {batches, _log} = with_log(fn -> collect(monitor, world) end)
    assert batches |> rows() |> values("health_unknown") == [0.0]

    set(world, :incidents, {:ok, [@first, @second]})
    rows = monitor |> collect(world) |> rows()
    assert values(rows, "health_unknown", %{"relay_address" => @second}) == [0.0]
    # The relay in service is still asked, not retired.
    assert values(rows, "allocations", %{"relay_address" => @first}) == [6.0]
  end
end
