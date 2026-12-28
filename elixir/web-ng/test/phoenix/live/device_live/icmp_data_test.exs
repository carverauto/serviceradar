defmodule ServiceRadarWebNGWeb.DeviceLive.ICMPDataTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.DeviceLive.AvailabilityData
  alias ServiceRadarWebNGWeb.DeviceLive.ICMPData

  @moduletag :db_free
  @scope %{permissions: MapSet.new(["observability.metrics.view"])}
  @opts [time_range: "last_1h", bucket: "5m", aggregate: :avg, limit: 40]
  @host_alpha "sr:host-alpha"
  @host_bravo "sr:host-bravo"
  @table :icmp_data_test_stubs

  setup_all do
    :ets.new(@table, [:named_table, :public, :set])
    :ok
  end

  test "a sparse dedicated source does not hide sweep and legacy latency history" do
    respond_with([
      rows([point(@host_alpha, 250_000)]),
      rows([
        point(@host_alpha, 900_000),
        Map.put(point(@host_alpha, 500_000), "timestamp", "1999-06-15T00:05:00Z")
      ]),
      rows([
        Map.put(point(@host_alpha, 9.0), "timestamp", "1999-06-15T00:05:00Z"),
        Map.put(point(@host_alpha, 0.75), "timestamp", "1999-06-15T00:10:00Z")
      ])
    ])

    assert {:ok, result} = load([@host_alpha])

    assert Enum.map(result, &{&1["timestamp"], &1["value"]}) == [
             {"1999-06-15T00:00:00Z", 0.25},
             {"1999-06-15T00:05:00Z", 0.5},
             {"1999-06-15T00:10:00Z", 0.75}
           ]
  end

  test "loads latency sources concurrently while preserving source precedence" do
    parent = self()

    stub(fn query, _opts ->
      send(parent, {:source_ready, source_index(query), self()})
      assert_receive :release_source

      case source_index(query) do
        0 -> rows([point(@host_alpha, 250_000)])
        1 -> rows([point(@host_alpha, 900_000), point(@host_bravo, 750_000)])
        2 -> rows([point(@host_bravo, 9.0)])
      end
    end)

    # Observe all three workers before releasing any of them. A serial
    # implementation cannot reach the second source while the first is held.
    loading = Task.async(fn -> load([@host_alpha, @host_bravo]) end)

    workers =
      for source <- 0..2 do
        assert_receive {:source_ready, ^source, worker}
        worker
      end

    assert length(Enum.uniq(workers)) == 3
    Enum.each(Enum.reverse(workers), &send(&1, :release_source))
    assert {:ok, result} = Task.await(loading)

    assert Enum.map(result, &{&1["series"], &1["value"]}) == [
             {@host_alpha, 0.25},
             {@host_bravo, 0.75}
           ]
  end

  test "dedicated latency is preferred and canonical sub-millisecond values become milliseconds" do
    respond_with([rows([point(@host_alpha, 250_000)]), rows([]), rows([])])

    assert {:ok, [%{"value" => 0.25}]} = load([@host_alpha])
    queries = collect_queries(3)
    assert Enum.any?(queries, &(&1 =~ "metric_type:icmp metric_name:icmp_response_time_ns"))
    assert Enum.any?(queries, &(&1 =~ "time:last_1h bucket:5m agg:avg series:uid"))
    refute_receive {:icmp_query, _, _}
  end

  test "sweep latency includes devices with no dedicated latency samples" do
    respond_with([
      rows([point(@host_alpha, 500_000)]),
      rows([point(@host_bravo, 750_000)]),
      rows([])
    ])

    assert {:ok, result} = load([@host_alpha, @host_bravo])

    assert Enum.map(result, &{&1["series"], &1["value"]}) == [
             {@host_alpha, 0.5},
             {@host_bravo, 0.75}
           ]

    queries = collect_queries(3)
    sweep = Enum.find(queries, &(&1 =~ "metric_type:sweep metric_name:sweep.host.icmp_response_time_ns"))
    assert sweep =~ ~s[uid:("#{@host_alpha}","#{@host_bravo}")]
    refute_receive {:icmp_query, _, _}
  end

  test "legacy ICMP rows remain supported without mixing modern loss or availability metrics" do
    respond_with([
      rows([]),
      rows([]),
      rows([
        point(@host_alpha, 1.25),
        Map.put(point(@host_alpha, 2_000_000), "timestamp", "1999-06-15T00:05:00Z")
      ])
    ])

    assert {:ok, result} = load([@host_alpha])
    assert Enum.map(result, & &1["value"]) == [1.25, 2.0]
    queries = collect_queries(3)

    assert Enum.any?(
             queries,
             &(&1 =~ ~s(!metric_name:["icmp_response_time_ns","icmp_packet_loss","icmp_available"]))
           )
  end

  test "one source per device bucket prevents duplicates from overlapping producers" do
    respond_with([
      rows([point(@host_alpha, 500_000)]),
      rows([point(@host_alpha, 900_000), point(@host_bravo, 750_000)]),
      rows([])
    ])

    assert {:ok, result} = load([@host_alpha, @host_bravo])

    assert Enum.map(result, &{&1["series"], &1["value"]}) == [
             {@host_alpha, 0.5},
             {@host_bravo, 0.75}
           ]
  end

  test "availability selects authoritative status gauges without scaling their values" do
    respond_with([rows([]), rows([point(@host_alpha, 1)])])

    assert %{total_checks: 1, online_checks: 1, uptime_pct: 100.0} =
             AvailabilityData.load_availability(__MODULE__, @host_alpha, @scope,
               now: ~U[1999-06-16 00:00:00Z],
               converged?: false
             )

    queries = collect_queries(2)
    dedicated = Enum.find(queries, &(&1 =~ "metric_name:icmp_available"))
    sweep = Enum.find(queries, &(&1 =~ "metric_name:sweep.host.available"))
    assert dedicated =~ "time:[1999-06-15T00:00:00Z,1999-06-16T00:00:00Z] bucket:30m agg:max"
    assert sweep =~ "bucket:30m agg:max series:target_device_ip"
    assert sweep =~ "limit:500"
    refute_receive {:icmp_query, _, _}
  end

  test "selected canonical agent scopes both producers before aggregating failures" do
    respond_with([rows([point(@host_alpha, 1)]), rows([point(@host_alpha, 0)])])

    assert {:ok, [%{"value" => 1}]} =
             ICMPData.load_availability(
               __MODULE__,
               @host_alpha,
               @scope,
               Keyword.put(@opts, :agent_id, "agent-north")
             )

    for query <- collect_queries(2) do
      assert query =~ ~s(agent_id:"agent-north")
      assert query =~ "agg:min"
    end
  end

  test "unselected observers use available-wins instead of poisoning a bucket with another agent's failure" do
    respond_with([rows([point(@host_alpha, 0), point(@host_alpha, 1)]), rows([])])

    assert {:ok, [%{"value" => 1}]} =
             ICMPData.load_availability(__MODULE__, @host_alpha, @scope, @opts)

    for query <- collect_queries(2) do
      assert query =~ "agg:max"
      refute query =~ "agent_id:"
    end
  end

  test "query errors propagate the first error in source order" do
    gate = make_ref()
    parent = self()

    stub(fn query, _opts ->
      case source_index(query) do
        0 ->
          send(parent, {:first_waiting, self(), gate})

          receive do
            {:release, ^gate} -> {:error, :query_unavailable}
          after
            500 -> {:error, :timed_out}
          end

        1 ->
          {:error, :later_source_error}

        2 ->
          rows([])
      end
    end)

    task = Task.async(fn -> load([@host_alpha]) end)
    assert_receive {:first_waiting, worker, ^gate}
    send(worker, {:release, gate})

    assert {:error, :query_unavailable} = Task.await(task, 1_000)
  end

  test "unexpected responses fail explicitly" do
    respond_with([{:ok, %{}}, rows([]), rows([])])
    assert {:error, :invalid_icmp_metrics_response} = load([@host_alpha])
  end

  test "invalid numeric rows are ignored and empty sources remain empty" do
    respond_with([rows([point(@host_alpha, "invalid")]), rows([]), rows([])])
    assert {:ok, []} = load([@host_alpha])
  end

  test "no requested devices performs no queries" do
    assert {:ok, []} = load([])
    refute_receive {:icmp_query, _, _}
  end

  def query(query, opts) do
    {owner, fun} = lookup_stub()
    fun.(owner, query, opts)
  end

  defp load(uids), do: ICMPData.load(__MODULE__, uids, @scope, @opts)

  defp respond_with(responses) do
    stub(fn query, opts ->
      send(owner_pid(), {:icmp_query, query, opts})
      Enum.at(responses, source_index(query)) || rows([])
    end)
  end

  defp stub(fun) do
    owner = self()
    :ets.insert(@table, {owner, fn _owner, query, opts -> fun.(query, opts) end})
    on_exit(fn -> :ets.delete(@table, owner) end)
  end

  defp lookup_stub do
    owner = owner_pid()
    [{^owner, fun}] = :ets.lookup(@table, owner)
    {owner, fun}
  end

  defp owner_pid do
    case Process.get(:"$callers") do
      [_ | _] = callers -> List.last(callers)
      _ -> self()
    end
  end

  defp collect_queries(count) do
    for _ <- 1..count do
      assert_receive {:icmp_query, query, %{scope: @scope}}
      query
    end
  end

  defp source_index(query) do
    cond do
      query =~ "metric_name:icmp_response_time_ns" -> 0
      query =~ "metric_name:sweep.host.icmp_response_time_ns" -> 1
      query =~ "!metric_name:" -> 2
      query =~ "metric_name:icmp_available" -> 0
      query =~ "metric_name:sweep.host.available" -> 1
    end
  end

  defp rows(points), do: {:ok, %{"results" => points}}

  defp point(uid, value) do
    %{"series" => uid, "value" => value, "timestamp" => "1999-06-15T00:00:00Z"}
  end
end
