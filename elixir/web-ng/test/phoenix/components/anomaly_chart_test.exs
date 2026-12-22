defmodule ServiceRadarWebNGWeb.Observability.AnomalyChartTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.AsyncResult
  alias ServiceRadarWebNGWeb.AnomalySeriesKey
  alias ServiceRadarWebNGWeb.Observability.AnomalyChart
  alias ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries

  @moduletag :unit
  @moduletag :db_free
  @key "v2|metric=#{Base.encode16("cpu.usage_percent")}|tag_#{Base.encode16("core_id")}=#{Base.encode16("8")}"

  test "an alert and an event show the same measurements with the appropriate marker" do
    ctx = Map.put(context(), :severity, "high")
    {:ok, panels} = AnomalyChart.load(__MODULE__, ctx, :viewer)

    for {source, marker} <- [alert: "Alert triggered", event: "Event recorded"] do
      html =
        render_component(&AnomalyChart.chart/1,
          ctx: ctx,
          timezone: "Etc/UTC",
          source: source,
          measurement: AsyncResult.ok(panels)
        )

      assert html =~ "CPU usage · Core 8"
      assert html =~ marker
    end
  end

  test "alert series select the same dimensions, units and aggregation as events" do
    for {metric, class, index, tags, expected, unit} <- [
          {"memory.used_percent", "sysmon.memory", nil, %{}, "sort:timestamp:asc", :percent},
          {"cpu.usage_percent", "sysmon.cpu", nil, %{}, "agg:avg", :percent},
          {"disk.used_percent", "sysmon.disk", nil, %{"mount_point" => "/archive"}, ~s(tags.mount_point:"/archive"),
           :percent},
          {"temperature", "snmp", nil, %{"sensor" => "cabinet"}, ~s(tags.sensor:"cabinet"), :number},
          {"network.bytes_recv", "sysmon.network", "6", %{}, "agg:rate", :bytes_per_sec},
          {"ifOutUcastPkts", "snmp", "9", %{}, "agg:rate", :count_per_sec}
        ] do
      key =
        [
          "v2",
          "metric=#{Base.encode16(metric)}",
          "class=#{Base.encode16(class)}",
          if(index, do: "if_index=#{Base.encode16(index)}")
          | Enum.map(tags, fn {k, v} -> "tag_#{Base.encode16(k)}=#{Base.encode16(v)}" end)
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("|")

      ctx =
        AnomalyMetricQueries.alert_context(AnomalySeriesKey.decode(key), %{
          device_uid: "sr:example",
          series_key: key,
          metric_name: metric
        })

      assert [query] = AnomalyMetricQueries.queries(ctx, "last_1h")
      assert query =~ expected
      assert query =~ ~s(metric_name:"#{metric}")
      if index, do: assert(query =~ "if_index:#{index}")
      assert {^unit, _} = AnomalyMetricQueries.measurement_unit(ctx, nil)
    end
  end

  test "an empty history never describes a marker that is not on screen" do
    html =
      render_component(&AnomalyChart.chart/1,
        ctx: context(),
        timezone: "Etc/UTC",
        source: :alert,
        measurement: AsyncResult.ok([])
      )

    assert html =~ "couldn’t match"
    refute html =~ "dashed line"
  end

  defp context do
    AnomalyMetricQueries.alert_context(AnomalySeriesKey.decode(@key), %{
      series_key: @key,
      metric_name: "cpu.usage_percent",
      device_uid: "node.example.com",
      event_id: "wrapper",
      event_time: ~U[2025-03-01 12:00:00Z]
    })
  end

  test "the linked source selects the reporting agent and only the affected core" do
    assert {:ok, [%{assigns: %{series_points: [{_, [{_, 12.0}, {_, 41.0}]}]}}]} =
             AnomalyChart.load(__MODULE__, context(), :viewer)

    assert_received {:metrics, query}
    assert query =~ ~s(device_id:"sr:example")
    assert query =~ ~s(tags.core_id:"8")
    assert query =~ "time:[2025-03-01T10:00:00Z,2025-03-01T14:00:00Z]"
    refute query =~ "agg:avg"
  end

  test "a different source series cannot disambiguate a shared hostname" do
    assert {:ok, []} = AnomalyChart.load(__MODULE__, %{context() | series_key: "other"}, :viewer)
    refute_received {:metrics, _}
  end

  def query("in:events id:\"wrapper\"" <> _, %{scope: :viewer}),
    do: rows([%{"unmapped" => %{"source_event_id" => "source"}}])

  def query("in:events id:\"source\"" <> _, %{scope: :viewer}),
    do: rows([%{"unmapped" => %{"source_identity" => %{"series_key" => @key, "agent_id" => "sample-agent"}}}])

  def query(~s(in:devices hostname:"node.example.com" agent_id:"sample-agent" limit:2), %{scope: :viewer}),
    do: rows([%{"uid" => "sr:example"}])

  def query("in:devices hostname:\"node.example.com\" limit:2", %{scope: :viewer}),
    do: rows([%{"uid" => "sr:first"}, %{"uid" => "sr:second"}])

  def query("in:timeseries_metrics " <> query, %{scope: :viewer}) do
    send(self(), {:metrics, query})

    rows([
      %{"timestamp" => "2025-03-01T12:00:00Z", "value" => 41},
      %{"timestamp" => "2025-03-01T11:59:00Z", "value" => 12}
    ])
  end

  defp rows(list), do: {:ok, %{"results" => list}}
end
