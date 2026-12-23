defmodule ServiceRadarWebNG.Dashboards.PanelDataTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.Authored.Visuals
  alias ServiceRadarWebNG.Dashboards.PanelData

  @moduletag :db_free

  describe "gauge" do
    test "shows the share of the total and the tone of the highest threshold it reached" do
      display = %{
        "thresholds" => [
          %{"value" => 90, "tone" => "error"},
          %{"at" => "70", "level" => "warning"},
          %{"value" => "soon", "tone" => "success"}
        ]
      }

      gauge = fn used ->
        panel = panel(:gauge, %{"value_field" => "used", "denominator_field" => "size"}, display)
        {:gauge, gauge} = build(panel, [%{"used" => used, "size" => 200}])
        {gauge.text, gauge.tone, gauge.context}
      end

      assert gauge.(120) == {"60.0", "primary", "120 of 200 size"}
      assert gauge.(140) == {"70.0", "warning", "140 of 200 size"}
      assert gauge.(500) == {"100.0", "error", "500 of 200 size"}
    end

    test "a query without the number has none, instead of a real zero" do
      panel = panel(:gauge, %{"value_field" => "used", "denominator_field" => "size"})

      assert {:gauge, %{numerator: nil, denominator: nil, percent: nil, text: "\u2014"}} = build(panel, [])

      assert {:gauge, missing} = build(panel, [%{"used" => nil, "size" => 10}])
      assert %{numerator: nil, denominator: 10.0, percent: nil, text: "\u2014", tone: "primary"} = missing
      assert {missing.numerator_text, missing.context} == {"\u2014 Used", "\u2014 of 10 size"}

      assert {:gauge, zero} = build(panel, [%{"used" => 0, "size" => 10}])
      assert %{numerator: +0.0, percent: +0.0, text: "0.0"} = zero
      assert {zero.numerator_text, zero.context} == {"0 Used", "0 of 10 size"}
    end

    test "a total field whose value is missing gives no percentage; no total field means a percentage" do
      configured = panel(:gauge, %{"value_field" => "used", "denominator_field" => "size"})

      assert {:gauge, %{percent: nil, text: "\u2014", denominator: nil}} =
               build(configured, [%{"used" => 5, "size" => nil}])

      assert {:gauge, %{percent: 5.0, denominator: 0.0}} = build(configured, [%{"used" => 5, "size" => 0}])

      unconfigured = panel(:gauge, %{"value_field" => "used"})
      assert {:gauge, %{percent: 50.0, denominator: nil, text: "50.0"}} = build(unconfigured, [%{"used" => 50}])
    end

    test "a grouped count that is missing leaves the share missing" do
      panel = panel(:availability, %{"value_field" => "count", "label_field" => "is_available"})

      assert {:availability, %{numerator: nil, denominator: nil, percent: nil}} =
               build(panel, [%{"is_available" => true, "count" => nil}, %{"is_available" => false, "count" => 3}])

      assert {:availability, %{numerator: 3.0, denominator: nil, percent: nil}} =
               build(panel, [%{"is_available" => true, "count" => 3}, %{"is_available" => false, "count" => nil}])

      assert {:availability, %{numerator: +0.0, denominator: 3.0, percent: +0.0}} =
               build(panel, [%{"is_available" => true, "count" => 0}, %{"is_available" => false, "count" => 3}])
    end

    test "a gauge has the points of its trend query, and none without one" do
      panel = panel(:gauge, %{"value_field" => "used", "denominator_field" => "size"})

      rows = [
        %{"timestamp" => "2026-06-12T12:00:00Z", "used" => 7},
        %{"timestamp" => "2026-06-11T12:00:00Z", "used" => 5}
      ]

      trend = {:ok, %{rows: rows, fields: Visuals.infer_fields(rows)}}

      assert {:gauge, %{trend: [{"2026-06-11T12:00:00Z", 5.0}, {"2026-06-12T12:00:00Z", 7.0}]}} =
               build(panel, [%{"used" => 7, "size" => 10}], trend)

      assert {:gauge, %{trend: nil}} = build(panel, [%{"used" => 7, "size" => 10}])
    end

    test "availability adds up grouped rows and names what it counts" do
      panel = panel(:availability, %{"value_field" => "count", "label_field" => "is_available"})

      rows = [
        %{"is_available" => false, "count" => 12},
        %{"is_available" => "true", "count" => 3},
        %{"is_available" => nil, "count" => 100}
      ]

      assert {:availability, gauge} = build(%{panel | srql_query: "in:gateways type:edge"}, rows)
      assert %{numerator: 3.0, denominator: 15.0, text: "20.0"} = gauge
      assert gauge.context == "3 of 15 gateways available"
      assert {gauge.numerator_text, gauge.denominator_text} == {"3 available", "15 monitored"}
    end
  end

  describe "charts" do
    test "a line uses the time and a bar the name; rows without a number are left out" do
      rows = [
        %{"at" => ~N[2026-06-12 10:00:00], "site" => "SITE01", "value" => "7.5"},
        %{"at" => ~N[2026-06-12 11:00:00], "site" => "SITE02", "value" => "n/a"},
        %{"at" => ~N[2026-06-12 12:00:00], "site" => "", "value" => nil}
      ]

      binding = %{"value_field" => "value", "time_field" => "at", "label_field" => "site"}

      assert {:series, %{points: points}} = build(panel(:line, binding), rows)
      assert Enum.map(points, &{&1.name, &1.value}) == [{"2026-06-12T10:00:00Z", 7.5}, {"2026-06-12T12:00:00Z", nil}]

      assert {:categories, %{points: points}} = build(panel(:bar, binding), rows)
      assert Enum.map(points, &{&1.name, &1.value_text}) == [{"SITE01", "7.50"}, {"Row 3", "\u2014"}]
    end

    test "a line without a time has categories" do
      rows = [%{"site" => "SITE01", "value" => 1}]
      assert {:categories, %{points: [%{name: "SITE01"}]}} = build(panel(:line, %{}), rows)
    end

    test "a line with one row without a time keeps every sample as a category" do
      rows = [%{"at" => "2026-06-12T10:00:00Z", "value" => 5}, %{"at" => nil, "value" => 9}]
      binding = %{"value_field" => "value", "time_field" => "at"}

      assert {:categories, %{points: points}} = build(panel(:line, binding), rows)
      assert Enum.map(points, &{&1.name, &1.value}) == [{"2026-06-12T10:00:00Z", 5.0}, {"Row 2", 9.0}]
    end

    test "a chart without a number field has no points" do
      rows = [%{"site" => "SITE01"}, %{"site" => "SITE02"}]

      assert {:categories, %{points: []}} = build(panel(:bar, %{}), rows)
      assert {:series, %{points: []}} = build(panel(:line, %{}), rows)
    end

    test "true and false of an availability field become words" do
      rows = [%{"is_available" => true, "count" => 1}, %{"is_available" => false, "count" => 2}]
      panel = panel(:category, %{"label_field" => "is_available", "value_field" => "count"})

      assert {:categories, %{points: [%{name: "Available"}, %{name: "Unavailable"}]}} = build(panel, rows)
    end
  end

  describe "capacity forecast" do
    @forecasts [
      %{
        "forecasted_at" => "2026-06-12T12:00:00Z",
        "horizon_ends_at" => "2026-09-10T12:00:00Z",
        "resource_label" => "uplink-a",
        "current_value" => "63.5",
        "projected_value" => 91.2,
        "lower_bound" => 84,
        "upper_bound" => 99,
        "exhaustion_threshold" => 80,
        "projected_exhaustion_at" => "2026-08-01T12:00:00Z"
      },
      %{
        "forecasted_at" => "2026-06-11T12:00:00Z",
        "horizon_ends_at" => "2026-09-09T12:00:00Z",
        "resource_label" => "uplink-a",
        "current_value" => 61,
        "projected_value" => 87,
        "exhaustion_threshold" => 80
      }
    ]

    test "is recognized by its setting or by its fields" do
      assert {:forecast, _} = build(panel(:line, %{}), @forecasts)
      assert {:forecast, _} = build(panel(:area, %{}, %{"capacity_forecast" => true}), [])
      assert {:series, _} = build(panel(:line, %{}), Enum.map(@forecasts, &Map.delete(&1, "horizon_ends_at")))
      assert {:categories, _} = build(panel(:bar, %{}), @forecasts)
    end

    test "rows without a current or a projected field are no forecasts; one of the two is enough" do
      forced = panel(:line, %{}, %{"capacity_forecast" => true})
      rows = [%{"forecasted_at" => "2026-06-12T12:00:00Z", "resource_label" => "uplink-a"}]

      assert {:forecast, %{rows: []}} = build(forced, rows)

      assert {:forecast, %{rows: [%{current: nil, projected: 87.0}]}} =
               build(forced, [Map.put(hd(rows), "projected_value", 87)])
    end

    test "is sorted by time and keeps bounds, threshold and exhaustion" do
      assert {:forecast, %{rows: [first, second]}} = build(panel(:line, %{}), @forecasts)

      assert first.forecasted_at == "2026-06-11T12:00:00Z"
      assert %{current: 61.0, lower: nil, exhaustion_at: nil} = first

      assert %{
               label: "uplink-a",
               current: 63.5,
               current_text: "63.50",
               projected: 91.2,
               lower: 84.0,
               upper: 99.0,
               threshold: 80.0,
               threshold_text: "80",
               exhaustion_at: "2026-08-01T12:00:00Z"
             } = second
    end
  end

  test "a status list finds the name and the state of each row" do
    rows = [
      %{"hostname" => "host01.example.com", "state" => "DOWN", "note" => "No answer"},
      %{"hostname" => "host02.example.com", "state" => "standby", "note" => nil}
    ]

    assert {:status_list, %{items: items}} = build(panel(:status_list, %{"value_field" => "note"}), rows)

    assert items == [
             %{label: "host01.example.com", tone: :error, status_text: "DOWN", detail: "No answer"},
             %{label: "host02.example.com", tone: :neutral, status_text: "standby", detail: nil}
           ]
  end

  test "a trend has its points in time order, with epoch times as instants" do
    rows = [%{"timestamp" => 1_782_211_800, "value" => 75}, %{"timestamp" => 1_782_211_200, "value" => 50}]
    trend = {:ok, %{rows: rows, fields: Visuals.infer_fields(rows)}}
    panel = panel(:stat, %{"value_field" => "value"})

    assert {:value, %{trend: points}} = build(panel, [%{"value" => 75}], trend)
    assert points == [{"2026-06-23T10:40:00Z", 50.0}, {"2026-06-23T10:50:00Z", 75.0}]

    assert {:value, %{trend: nil}} = build(panel, [%{"value" => 75}], {:error, :syntax_error})
  end

  test "a stat without a number shows a dash, and a real zero a zero" do
    panel = panel(:stat, %{"value_field" => "value"})

    assert {:value, %{value: nil, text: "\u2014"}} = build(panel, [%{"value" => nil, "other" => 7}])
    assert {:value, %{value: +0.0, text: "0.00"}} = build(panel, [%{"value" => 0, "other" => 7}])
    assert {:value, %{value: 7.0}} = build(panel(:stat, %{}), [%{"value" => nil, "other" => 7}])
  end

  test "a stat aggregate leaves out missing values; a count over no rows is zero" do
    stat = fn aggregate, values ->
      panel = panel(:stat, %{"value_field" => "value", "aggregate" => aggregate})
      {:value, %{value: value}} = build(panel, Enum.map(values, &%{"value" => &1}))
      value
    end

    assert stat.("avg", [10, nil]) == 10.0
    assert stat.("avg", [10, 0]) == 5.0
    assert stat.("min", [nil, 4]) == 4.0
    assert stat.("min", [0, 4]) == 0.0
    assert stat.("max", [nil]) == nil
    assert stat.("sum", []) == nil
    assert stat.("sum", [0]) == 0.0
    assert stat.("count", []) == 0
    assert stat.("count", [nil, 3]) == 2
  end

  test "a pivot leaves out missing values, and a cell without any stays missing" do
    rows = [
      %{"site" => "SITE01", "status" => "up", "value" => 10},
      %{"site" => "SITE01", "status" => "up", "value" => nil},
      %{"site" => "SITE01", "status" => "down", "value" => nil},
      %{"site" => "SITE02", "status" => "up", "value" => 0}
    ]

    pivot = fn aggregate ->
      binding = %{"row_field" => "site", "column_field" => "status", "value_field" => "value", "aggregate" => aggregate}
      {:pivot, %{rows: rows}} = build(panel(:pivot, binding), rows)
      Enum.map(rows, &{&1.values["down"], &1.values["up"], &1.total})
    end

    assert pivot.("avg") == [{nil, 10.0, 10.0}, {nil, 0.0, 0.0}]
    assert pivot.("sum") == [{nil, 10.0, 10.0}, {nil, 0.0, 0.0}]
    assert pivot.("min") == [{nil, 10.0, 10.0}, {nil, 0.0, 0.0}]
    assert pivot.("count") == [{1, 2, 3}, {0, 1, 1}]
  end

  test "a type this version does not know is a table" do
    assert {:table, %{rows: [%{"site" => "SITE01"}]}} = build(panel(:heatmap, %{}), [%{"site" => "SITE01"}])
  end

  defp build(panel, rows, trend \\ nil) do
    PanelData.build(panel, %{rows: rows, fields: Visuals.infer_fields(rows)}, trend)
  end

  defp panel(type, binding, display \\ %{}) do
    %{
      id: "panel-1",
      title: "Panel",
      srql_query: "in:devices",
      visual_type: type,
      data_binding: binding,
      display_config: display,
      visual_config: %{}
    }
  end
end
