defmodule ServiceRadarWebNGWeb.DeviceLive.AvailabilityDataTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.DeviceLive.AvailabilityData

  @moduletag :db_free
  @now ~U[1999-06-16 12:15:00Z]
  @scope %{permissions: MapSet.new(["observability.metrics.view"])}
  @device_uid "sr:host-alpha"
  @current_address "192.0.2.10"
  @former_address "192.0.2.20"
  @table :availability_data_test_stubs

  setup_all do
    :ets.new(@table, [:named_table, :public, :set])
    :ok
  end

  test "a full day preserves unknown gaps and counts only observed status buckets" do
    respond_with([
      rows([
        point("1999-06-16T12:00:00Z", 1),
        point("1999-06-15T12:00:00Z", 0),
        point("1999-06-16T00:00:00Z", 1)
      ])
    ])

    result = load()
    assert result.window_start == ~U[1999-06-15 12:15:00Z]
    assert result.window_end == @now
    assert result.bucket_count == 49
    assert result.total_checks == 3
    assert result.online_checks == 2
    assert result.offline_checks == 1
    assert result.unknown_checks == 46
    assert result.uptime_pct == 66.7
    assert hd(result.segments).status == :offline
    assert List.last(result.segments).status == :online
    assert Enum.at(result.segments, 1).status == :unknown
    assert Enum.map(result.segments, & &1.timestamp) == Enum.sort(Enum.map(result.segments, & &1.timestamp))
    assert_in_delta Enum.sum(Enum.map(result.segments, & &1.width)), 100.0, 0.00001
    assert_in_delta hd(result.segments).width * 2, Enum.at(result.segments, 1).width, 0.00001

    queries = collect_queries(2)
    dedicated = Enum.find(queries, &(&1 =~ "metric_name:icmp_available"))
    sweep = Enum.find(queries, &(&1 =~ "metric_name:sweep.host.available"))
    assert dedicated =~ "time:[1999-06-15T12:15:00Z,1999-06-16T12:15:00Z]"
    assert dedicated =~ "agg:max"
    assert is_binary(sweep)
    refute_receive {:query, _, _}
  end

  test "a selected agent judges each address on its own and the device is up when any address was" do
    # The device answers at its current address; an address it no longer holds never does.
    samples_for_sweep([
      sample("1999-06-16T01:00:00Z", @current_address, [1, 1]),
      sample("1999-06-16T01:00:00Z", @former_address, [0, 0]),
      sample("1999-06-16T01:30:00Z", @current_address, [1, 0]),
      sample("1999-06-16T01:30:00Z", @former_address, [0, 0]),
      sample("1999-06-16T02:00:00Z", @current_address, [0, 0]),
      sample("1999-06-16T02:00:00Z", @former_address, [0, 0])
    ])

    result = load(agent_id: "agent-north")

    assert statuses(result, ~w(1999-06-16T01:00:00Z 1999-06-16T01:30:00Z 1999-06-16T02:00:00Z)) ==
             [:online, :offline, :offline]

    assert %{online_checks: 1, offline_checks: 2} = result

    for _source <- 1..2 do
      assert_receive {:query, query, _}
      assert query =~ ~s(agent_id:"agent-north")
      assert query =~ "agg:min series:target_device_ip"
    end
  end

  test "a device none of whose addresses answered any observer stays offline" do
    samples_for_sweep([
      sample("1999-06-16T01:00:00Z", @current_address, [0, 0]),
      sample("1999-06-16T01:00:00Z", @former_address, [0])
    ])

    result = load()
    assert statuses(result, ["1999-06-16T01:00:00Z"]) == [:offline]
    assert %{online_checks: 0, offline_checks: 1, uptime_pct: percent} = result
    assert percent == 0.0
  end

  test "unselected availability uses successful observations and leaves absent buckets unknown" do
    respond_with([rows([point("1999-06-16T01:00:00Z", 0), point("1999-06-16T01:00:00Z", 1)])])

    assert %{total_checks: 1, online_checks: 1, offline_checks: 0, unknown_checks: 48, uptime_pct: 100.0} =
             load()
  end

  test "a selected source with no samples stays unknown without querying other agents" do
    respond_with([rows([]), rows([])])
    assert %{total_checks: 0, uptime_pct: nil, unknown_checks: 49} = load(agent_id: "agent-north")

    for _source <- 1..2 do
      assert_receive {:query, query, _}
      assert query =~ ~s(agent_id:"agent-north")
    end
  end

  test "source selection normalizes both device row representations without using the linked agent" do
    assert AvailabilityData.source_agent_id(%{"availability_source_agent_id" => " agent-north "}) ==
             "agent-north"

    assert AvailabilityData.source_agent_id(%{availability_source_agent_id: "agent-north"}) == "agent-north"

    assert is_nil(
             AvailabilityData.source_agent_id(%{
               "availability_source_agent_id" => " ",
               "agent_id" => "agent-linked"
             })
           )

    assert is_nil(AvailabilityData.source_agent_id(nil))
  end

  test "missing dedicated observations fall back to sweep status with the same fixed window" do
    respond_with([rows([]), rows([point("1999-06-16T01:00:00Z", "0")])])
    assert %{offline_checks: 1, uptime_pct: percent} = load()
    assert percent == 0.0
    queries = collect_queries(2)
    dedicated = Enum.find(queries, &(&1 =~ "metric_name:icmp_available"))
    sweep = Enum.find(queries, &(&1 =~ "metric_name:sweep.host.available"))
    assert is_binary(dedicated)
    assert is_binary(sweep)

    assert Enum.find(String.split(dedicated), &String.starts_with?(&1, "time:")) ==
             Enum.find(String.split(sweep), &String.starts_with?(&1, "time:"))

    refute_receive {:query, _, _}
  end

  test "sweep fills gaps in preferred coverage while a preferred failure wins its own bucket" do
    respond_with([
      rows([point("1999-06-15T13:00:00Z", 0), point("1999-06-15T13:30:00Z", 1)]),
      rows([
        point("1999-06-15T14:00:00+01:00", 1),
        point("1999-06-16T11:30:00Z", 1),
        point("1999-06-16T12:00:00Z", 0)
      ])
    ])

    result = load()
    assert result.total_checks == 4
    assert result.online_checks == 2
    assert result.offline_checks == 2
    assert result.uptime_pct == 50.0
    assert Enum.find(result.segments, &(&1.timestamp == "1999-06-15T13:00:00Z")).status == :offline
    assert Enum.find(result.segments, &(&1.timestamp == "1999-06-16T11:30:00Z")).status == :online
    assert List.last(result.segments).status == :offline
  end

  test "a swept host that answers TCP but not ICMP reads as online" do
    respond_with([rows([]), rows([point("1999-06-16T01:00:00Z", 1)])])

    assert %{online_checks: 1, offline_checks: 0, uptime_pct: 100.0} = load()
    queries = collect_queries(2)
    sweep = Enum.find(queries, &(&1 =~ "metric_name:sweep.host.available"))
    assert is_binary(sweep)
    refute sweep =~ "icmp_available"
  end

  test "no authoritative observations means unknown coverage without a success percentage" do
    respond_with([rows([]), rows([])])
    result = load(now: ~U[1999-06-16 12:00:00Z])
    assert result.bucket_count == 48
    assert result.unknown_checks == 48
    assert result.total_checks == 0
    assert is_nil(result.uptime_pct)
    assert Enum.all?(result.segments, &(&1.status == :unknown))
    assert_receive {:query, _, _}
    assert_receive {:query, _, _}
    refute_receive {:query, _, _}
  end

  test "invalid statuses and timestamps cannot create online or offline observations" do
    respond_with([
      rows([
        point("1999-06-16T01:00:00Z", 2),
        point("not-a-timestamp", 1),
        point("1998-12-31T00:00:00Z", 1),
        point("1999-06-17T00:00:00Z", 0)
      ])
    ])

    assert %{total_checks: 0, uptime_pct: nil, unknown_checks: 49} = load()
  end

  test "a query failure does not become an unknown or healthy result or query an unsupported entity" do
    respond_with([{:error, :query_unavailable}, rows([])])
    assert is_nil(load())
    assert_receive {:query, query, %{scope: @scope}}
    assert query =~ "in:timeseries_metrics"

    # The concurrent sweep task may be cancelled before or after dispatching its query.
    receive do
      {:query, sweep_query, %{scope: @scope}} -> assert sweep_query =~ "in:timeseries_metrics"
    after
      0 -> :ok
    end

    refute_receive {:query, _, _}
  end

  describe "merged availability history" do
    # A managing controller decided the device available long before the window, while a
    # probing agent that cannot reach it reports failures: the timeline follows the badge.
    test "a device available since before the window is online in every bucket" do
      result = load_merged(%{state: :available, changed_at: ~U[1999-06-01 00:00:00Z]}, [])

      assert result.source == :merged
      assert result.bucket_count == 49
      assert result.online_checks == 49
      assert result.uptime_pct == 100.0

      assert_receive {:query, query, %{scope: @scope}}
      assert query =~ "in:device_availability_history"
      assert query =~ ~s(uid:"#{@device_uid}")
      assert query =~ "time:[1999-06-15T12:15:00Z,1999-06-16T12:15:00Z]"
      assert query =~ "sort:changed_at:desc limit:1000"
      refute_receive {:query, _, _}
    end

    test "time before the first recorded state is unknown, never synthesized" do
      # First decided at 10:00; a record without from_since closes an interval whose start
      # is not known, so it covers nothing.
      result =
        load_merged(
          %{state: :available, changed_at: ~U[1999-06-16 10:00:00Z]},
          [history("unknown", nil, "1999-06-16T10:00:00Z", "available")]
        )

      # 10:00 to 12:15 is the 10:00..12:00 buckets (5) plus the partial 12:00 bucket.
      assert result.online_checks == 5
      assert result.unknown_checks == 44
      assert result.offline_checks == 0
      assert result.uptime_pct == 100.0
      assert Enum.find(result.segments, &(&1.timestamp == "1999-06-16T09:30:00Z")).status == :unknown
    end

    test "any unavailable time marks its bucket offline with the minutes down, and uptime is time-weighted" do
      # Available all window except 03:10-03:20 (10 minutes down).
      result =
        load_merged(
          %{state: :available, changed_at: ~U[1999-06-16 03:20:00Z]},
          [
            history("available", "1999-06-01T00:00:00Z", "1999-06-16T03:10:00Z", "unavailable"),
            history("unavailable", "1999-06-16T03:10:00Z", "1999-06-16T03:20:00Z", "available")
          ]
        )

      bucket = Enum.find(result.segments, &(&1.timestamp == "1999-06-16T03:00:00Z"))
      assert bucket.status == :offline
      assert bucket.minutes_down == 10
      assert bucket.title == "Offline (10 min down)"
      assert result.offline_checks == 1
      assert result.online_checks == 48
      # 600 of 86_400 known seconds down.
      assert result.uptime_pct == Float.round((86_400 - 600) / 86_400 * 100.0, 1)
    end

    test "a change decided within the current second shows in the timeline the badge reflects" do
      # Available for weeks, then unavailable 0.7 seconds before the page reloads.
      now = ~U[1999-06-16 12:15:00.800000Z]

      respond_with([
        rows([history("available", "1999-06-01T00:00:00Z", "1999-06-16T12:15:00.100000Z", "unavailable")])
      ])

      result =
        load(
          now: now,
          converged?: true,
          merged_availability: %{state: :unavailable, changed_at: ~U[1999-06-16 12:15:00.100000Z]}
        )

      assert_receive {:query, query, _}
      assert query =~ "time:[1999-06-15T12:15:00Z,1999-06-16T12:15:00.800000Z]"

      assert result.window_end == now
      assert result.bucket_count == 49
      last = List.last(result.segments)
      assert last.timestamp == "1999-06-16T12:00:00Z"
      assert last.status == :offline
      assert last.minutes_down == 1
      assert result.offline_checks == 1
      assert result.online_checks == 48
      assert_in_delta Enum.sum(Enum.map(result.segments, & &1.width)), 100.0, 0.00001
    end

    test "an outage shorter than a second marks its bucket offline with one minute down" do
      # Unavailable from 03:10:00.100 to 03:10:00.400, within a single second.
      result =
        load_merged(
          %{state: :available, changed_at: ~U[1999-06-16 03:10:00.400000Z]},
          [
            history("available", "1999-06-01T00:00:00Z", "1999-06-16T03:10:00.100000Z", "unavailable"),
            history("unavailable", "1999-06-16T03:10:00.100000Z", "1999-06-16T03:10:00.400000Z", "available")
          ]
        )

      bucket = Enum.find(result.segments, &(&1.timestamp == "1999-06-16T03:00:00Z"))
      assert bucket.status == :offline
      assert bucket.minutes_down == 1
      assert bucket.title == "Offline (1 min down)"
      assert result.offline_checks == 1
      assert result.online_checks == 48
    end

    test "an unknown current decision leaves the time since it unknown" do
      result = load_merged(%{state: :unknown, changed_at: ~U[1999-06-01 00:00:00Z]}, [])
      assert result.unknown_checks == 49
      assert is_nil(result.uptime_pct)
    end

    test "a failed history query does not become an unknown or healthy timeline" do
      respond_with([{:error, :query_unavailable}])
      assert is_nil(load(converged?: true, merged_availability: %{state: :available}))
    end
  end

  test "a selected agent always reads that agent's probe history, labelled as such" do
    respond_with([rows([]), rows([])])
    result = load(agent_id: "agent-north", converged?: true, merged_availability: %{state: :available})
    assert result.source == :agent_probe
    assert_receive {:query, query, _}
    assert query =~ ~s(agent_id:"agent-north")
  end

  def query(query, opts) do
    owner = owner_pid()
    send(owner, {:query, query, opts})

    case :ets.lookup(@table, owner) do
      [{^owner, {:samples, samples}}] ->
        rows(aggregate(query, samples))

      [{^owner, {:responses, responses}}] ->
        Enum.at(responses, source_index(query)) || rows([])
    end
  end

  defp owner_pid do
    case Process.get(:"$callers") do
      [_ | _] = callers -> List.last(callers)
      _ -> self()
    end
  end

  defp collect_queries(count) do
    for _ <- 1..count do
      assert_receive {:query, query, %{scope: @scope}}
      query
    end
  end

  defp source_index(query) do
    cond do
      query =~ "in:device_availability_history" -> 0
      query =~ "metric_name:icmp_available" -> 0
      query =~ "metric_name:sweep.host.available" -> 1
    end
  end

  # Raw sweep samples, answered as SRQL answers a bucketed query: grouped by bucket and the
  # query's `series:` field, reduced with its `agg:`. The dedicated ICMP source has none.
  defp aggregate(query, samples) do
    if query =~ "metric_name:sweep.host.available" do
      [_, series] = Regex.run(~r/series:(\S+)/, query)
      [_, agg] = Regex.run(~r/agg:(min|max)/, query)
      reduce = if agg == "min", do: &Enum.min/1, else: &Enum.max/1

      samples
      |> Enum.group_by(&{&1["timestamp"], Map.fetch!(&1, series)}, & &1["value"])
      |> Enum.map(fn {{timestamp, key}, values} ->
        %{"timestamp" => timestamp, "series" => key, "value" => reduce.(values)}
      end)
    else
      []
    end
  end

  defp samples_for_sweep(samples) do
    owner = self()
    :ets.insert(@table, {owner, {:samples, List.flatten(samples)}})
    on_exit(fn -> :ets.delete(@table, owner) end)
  end

  defp sample(timestamp, address, values) do
    for value <- values do
      %{"timestamp" => timestamp, "uid" => @device_uid, "target_device_ip" => address, "value" => value}
    end
  end

  defp statuses(result, timestamps) do
    Enum.map(timestamps, fn timestamp ->
      Enum.find(result.segments, &(&1.timestamp == timestamp)).status
    end)
  end

  # Probe history unless a test selects the merged history (`converged?: true`).
  defp load(opts \\ []) do
    AvailabilityData.load_availability(
      __MODULE__,
      @device_uid,
      @scope,
      opts |> Keyword.put_new(:now, @now) |> Keyword.put_new(:converged?, false)
    )
  end

  defp load_merged(merged, records) do
    respond_with([rows(records)])
    load(converged?: true, merged_availability: merged)
  end

  defp history(from_state, from_since, changed_at, to_state) do
    %{
      "device_uid" => @device_uid,
      "from_state" => from_state,
      "from_since" => from_since,
      "changed_at" => changed_at,
      "to_state" => to_state
    }
  end

  defp respond_with([{:ok, _} = preferred]), do: respond_with([preferred, rows([])])

  defp respond_with(responses) do
    owner = self()
    :ets.insert(@table, {owner, {:responses, responses}})
    on_exit(fn -> :ets.delete(@table, owner) end)
  end

  defp rows(points), do: {:ok, %{"results" => points}}
  defp point(timestamp, value), do: %{"series" => @device_uid, "timestamp" => timestamp, "value" => value}
end
