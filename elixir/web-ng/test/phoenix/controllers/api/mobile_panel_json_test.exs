defmodule ServiceRadarWebNGWeb.Api.MobilePanelJSONTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadarWebNG.Dashboards.Authored.Visuals
  alias ServiceRadarWebNGWeb.Api.MobilePanelJSON
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData

  @moduletag :db_free

  test "a failed query says why without repeating what the server said" do
    error = fn reason -> show(:table, {:error, reason}) end

    assert %{data: nil, error: %{code: "forbidden"}} = error.(:forbidden)
    assert %{data: nil, error: %{code: "starrocks_required"}} = error.(:starrocks_required)
    assert %{data: nil, error: %{code: "query_failed", message: message}} = error.({:db, "relation secret_table"})
    refute message =~ "secret_table"
  end

  test "no measurement is null with a dash, never a zero, and a real zero stays zero" do
    assert %{value: nil, text: "\u2014", severity: nil} = show(:stat, []).data
    assert %{value: nil, text: "\u2014"} = show(:gauge, []).data
    assert %{ratio: nil, available: nil, total: nil, text: "\u2014"} = show(:availability, []).data

    assert %{value: 0, text: "0.00"} = show(:stat, [%{"value" => 0}]).data
    assert %{value: 0, text: "0.0"} = show(:gauge, [%{"value" => 0}]).data

    rows = [
      %{"timestamp" => "2026-06-12T10:00:00Z", "value" => 4},
      %{"timestamp" => "2026-06-12T11:00:00Z", "value" => nil},
      %{"timestamp" => "2026-06-12T12:00:00Z", "value" => 0}
    ]

    assert %{kind: "series", series: [%{points: points}]} = show(:line, rows).data
    assert points == [["2026-06-12T10:00:00Z", 4], ["2026-06-12T11:00:00Z", nil], ["2026-06-12T12:00:00Z", 0]]
  end

  test "data is truncated when the query reached its limit or the panel has no room" do
    row = %{"site" => "SITE01", "count" => 1}

    assert show(:table, List.duplicate(row, 100)).data.truncated == false
    assert %{truncated: true, rows: rows} = show(:table, List.duplicate(row, 101)).data
    assert length(rows) == 100

    limit = RuntimeData.row_limit(%{visual_type: :bar})
    assert show(:bar, List.duplicate(row, limit - 1)).data.truncated == false
    assert show(:bar, List.duplicate(row, limit)).data.truncated == true
  end

  test "a pivot is cut to a size a phone can hold, and a row's total still counts what is left out" do
    pair = fn site, status -> %{"site" => "SITE#{site}", "status" => "s#{status}", "count" => 2} end
    size = fn data -> {length(data.rows), length(data.columns), data.truncated} end

    wide = show(:pivot, Enum.map(100..159, &pair.(1, &1))).data
    assert size.(wide) == {1, 51, true}
    assert [%{cells: cells}] = wide.rows
    assert List.last(cells) == 120

    assert size.(show(:pivot, Enum.map(100..199, &pair.(&1, 1))).data) == {100, 2, false}
    assert size.(show(:pivot, Enum.map(100..200, &pair.(&1, 1))).data) == {100, 2, true}
  end

  test "table cells are single values, and a path column has the type of what it reaches" do
    rows = [
      %{"seen" => "2026-06-12T10:00:00", "details" => %{"port" => 443}},
      %{"seen" => ~U[2026-06-12 11:00:00Z], "details" => %{"port" => nil}}
    ]

    columns = [
      %{"field" => "seen", "label" => "Last seen"},
      %{"field" => "details"},
      %{"field" => "details", "path" => "port", "label" => "Port"}
    ]

    data = show(:table, rows, %{"table_columns" => columns}, [%{name: "seen", type: :datetime}]).data

    assert Enum.map(data.columns, &{&1.key, &1.label, &1.type}) == [
             {"seen", "Last seen", "datetime"},
             {"details", "Details", "object"},
             {"details.port", "Port", "number"}
           ]

    assert data.rows == [
             ["2026-06-12T10:00:00Z", ~s({"port":443}), 443],
             ["2026-06-12T11:00:00Z", ~s({"port":null}), nil]
           ]
  end

  test "a forecast is one series per line that has values" do
    rows = [
      %{
        "forecasted_at" => "2026-06-12T12:00:00Z",
        "horizon_ends_at" => "2026-09-10T12:00:00Z",
        "current_value" => 63.5,
        "projected_value" => 91,
        "exhaustion_threshold" => 80
      }
    ]

    assert %{kind: "series", style: "line", series: series} = show(:line, rows).data

    assert Enum.map(series, &{&1.name, &1.points}) == [
             {"Current", [["2026-06-12T12:00:00Z", 63.5]]},
             {"Projected", [["2026-06-12T12:00:00Z", 91]]},
             {"Threshold", [["2026-06-12T12:00:00Z", 80]]}
           ]
  end

  test "a camera grid reaches mobile as camera_grid with table data" do
    rows = [%{"name" => "North Gate", "status" => "online"}]

    assert %{type: "camera_grid", error: nil, data: %{kind: "table", rows: [["North Gate", "online"]]}} =
             show(:camera_grid, rows)
  end

  test "a kpi_grid evaluates items, units, captions, missing values, and threshold bands" do
    rows = [%{"lcp_ms" => 2600, "availability" => 95, "missing" => nil}]

    display = %{
      "kpi_items" => [
        %{
          "field" => "lcp_ms",
          "label" => "LCP p75",
          "unit" => "ms",
          "caption" => "Largest Contentful Paint",
          "thresholds" => %{"direction" => "lower_is_better", "warning" => 2500, "critical" => 4000}
        },
        %{
          "field" => "availability",
          "label" => "Uptime",
          "unit" => "%",
          "thresholds" => %{"warning" => 99, "critical" => 95}
        },
        %{"field" => "missing", "label" => "Missing"}
      ]
    }

    assert %{kind: "kpi_grid", items: items} = show(:kpi_grid, rows, display).data

    assert items == [
             %{
               label: "LCP p75",
               value: 2600,
               text: "2600.00",
               unit: "ms",
               severity: "warning",
               caption: "Largest Contentful Paint"
             },
             %{
               label: "Uptime",
               value: 95,
               text: "95.00",
               unit: "%",
               severity: "critical",
               caption: nil
             },
             %{
               label: "Missing",
               value: nil,
               text: "\u2014",
               unit: nil,
               severity: nil,
               caption: nil
             }
           ]
  end

  test "a multi-series line emits all series and threshold lines, and omits thresholds when unconfigured" do
    rows = [
      %{"bucket" => "2026-06-12T11:00:00Z", "lcp" => 2100, "ttfb" => 320},
      %{"bucket" => "2026-06-12T10:00:00Z", "lcp" => 1800, "ttfb" => 280}
    ]

    binding = %{
      "time_field" => "bucket",
      "series_fields" => [
        %{"field" => "lcp", "label" => "LCP"},
        %{"field" => "ttfb", "label" => "TTFB"}
      ]
    }

    display = %{
      "unit" => "ms",
      "thresholds" => [
        %{"value" => 2500, "tone" => "warning", "label" => "Good"},
        %{"value" => 4000, "tone" => "error", "label" => "Poor"}
      ]
    }

    data = show(:line, rows, display, [], binding).data
    assert data.kind == "series"
    assert data.style == "line"
    assert data.unit == "ms"

    assert Enum.map(data.series, &{&1.name, &1.points}) == [
             {"LCP", [["2026-06-12T10:00:00Z", 1800], ["2026-06-12T11:00:00Z", 2100]]},
             {"TTFB", [["2026-06-12T10:00:00Z", 280], ["2026-06-12T11:00:00Z", 320]]}
           ]

    assert data.thresholds == [
             %{value: 2500, severity: "warning", label: "Good"},
             %{value: 4000, severity: "critical", label: "Poor"}
           ]

    plain = show(:line, rows, %{}, [], binding).data
    refute Map.has_key?(plain, :thresholds)
  end

  test "a multi-series line keeps every series when a row's time is not a time" do
    rows = [
      %{"bucket" => "2026-06-12T10:00:00Z", "region" => "east", "lcp" => 1800, "ttfb" => 280},
      %{"bucket" => "late", "region" => "west", "lcp" => 1900, "ttfb" => 300},
      %{"bucket" => "2026-06-12T11:00:00Z", "region" => "east", "lcp" => 2100, "ttfb" => 320}
    ]

    binding = %{
      "time_field" => "bucket",
      "label_field" => "region",
      "series_fields" => [
        %{"field" => "lcp", "label" => "LCP"},
        %{"field" => "ttfb", "label" => "TTFB"}
      ]
    }

    data = show(:area, rows, %{}, [], binding).data
    assert data.kind == "series"
    assert data.style == "area"

    assert Enum.map(data.series, &{&1.name, &1.points}) == [
             {"LCP", [["2026-06-12T10:00:00Z", 1800], ["2026-06-12T11:00:00Z", 2100]]},
             {"TTFB", [["2026-06-12T10:00:00Z", 280], ["2026-06-12T11:00:00Z", 320]]}
           ]
  end

  test "a multi-series line keeps every series on the same timestamps, with null where a sample is missing" do
    rows = [
      %{"bucket" => "2026-06-12T11:00:00Z", "lcp" => 2100, "ttfb" => 320},
      %{"bucket" => "2026-06-12T10:00:00Z", "lcp" => 1800},
      %{"bucket" => "2026-06-12T12:00:00Z", "lcp" => 2300, "ttfb" => "n/a"}
    ]

    binding = %{
      "time_field" => "bucket",
      "series_fields" => [
        %{"field" => "lcp", "label" => "LCP"},
        %{"field" => "ttfb", "label" => "TTFB"}
      ]
    }

    data = show(:line, rows, %{}, [], binding).data

    assert Enum.map(data.series, &{&1.name, &1.points}) == [
             {"LCP",
              [
                ["2026-06-12T10:00:00Z", 1800],
                ["2026-06-12T11:00:00Z", 2100],
                ["2026-06-12T12:00:00Z", 2300]
              ]},
             {"TTFB",
              [
                ["2026-06-12T10:00:00Z", nil],
                ["2026-06-12T11:00:00Z", 320],
                ["2026-06-12T12:00:00Z", nil]
              ]}
           ]
  end

  test "stat and bar panels evaluate display_config thresholds" do
    band = %{"direction" => "lower_is_better", "warning" => 2500, "critical" => 4000}

    assert %{severity: "critical"} =
             show(:stat, [%{"val" => 4200}], %{"thresholds" => band}, [], %{"value_field" => "val"}).data

    rules = [
      %{"value" => 10, "tone" => "success"},
      %{"value" => 50, "tone" => "warning"},
      %{"value" => 90, "tone" => "error"}
    ]

    assert %{severity: "ok"} =
             show(:stat, [%{"val" => 20}], %{"thresholds" => rules}, [], %{"value_field" => "val"}).data

    bar_rows = [
      %{"route" => "/a", "lcp" => 1200},
      %{"route" => "/b", "lcp" => 3000},
      %{"route" => "/c", "lcp" => 4500}
    ]

    bar =
      show(
        :bar,
        bar_rows,
        %{"thresholds" => band},
        [],
        %{"label_field" => "route", "value_field" => "lcp"}
      ).data

    assert Enum.map(bar.items, &{&1.label, &1.severity}) == [
             {"/a", "ok"},
             {"/b", "warning"},
             {"/c", "critical"}
           ]
  end

  test "table emits unit, row_severities, and row_details only when configured" do
    rows = [
      %{"route" => "/home", "lcp_ms" => 1800, "origin" => "https://portal.example.com", "device_uid" => "dev-1"},
      %{"route" => "/cart", "lcp_ms" => 4300, "origin" => "https://shop.example.com", "device_uid" => nil}
    ]

    plain = show(:table, rows).data
    refute Map.has_key?(plain, :row_severities)
    refute Map.has_key?(plain, :row_details)
    refute Enum.any?(plain.columns, &Map.has_key?(&1, :unit))

    display = %{
      "table_columns" => [
        %{"field" => "route", "label" => "Route"},
        %{
          "field" => "lcp_ms",
          "label" => "LCP",
          "unit" => "ms",
          "thresholds" => %{"direction" => "lower_is_better", "warning" => 2500, "critical" => 4000}
        }
      ],
      "sheet" => %{
        "title_field" => "route",
        "fields" => ["origin", "lcp_ms"],
        "link" => %{"type" => "device", "field" => "device_uid"}
      }
    }

    data = show(:table, rows, display).data
    assert Enum.map(data.columns, &Map.get(&1, :unit)) == [nil, "ms"]
    assert data.row_severities == [[nil, "ok"], [nil, "critical"]]

    assert data.row_details == [
             %{
               title: "/home",
               fields: [
                 %{label: "Origin", value: "https://portal.example.com"},
                 %{label: "LCP", value: "1800"}
               ],
               link: %{type: "device", id: "dev-1"}
             },
             %{
               title: "/cart",
               fields: [
                 %{label: "Origin", value: "https://shop.example.com"},
                 %{label: "LCP", value: "4300"}
               ],
               link: nil
             }
           ]
  end

  defp show(type, result, display \\ %{}, fields \\ [], binding \\ %{})

  defp show(type, rows, display, fields, binding) when is_list(rows) do
    inferred = Enum.reject(Visuals.infer_fields(rows), fn field -> Enum.any?(fields, &(&1.name == field.name)) end)
    show(type, {:ok, %{rows: rows, fields: fields ++ inferred}}, display, [], binding)
  end

  defp show(type, result, display, _fields, binding) do
    panel = %DashboardPanel{
      id: "00000000-0000-4000-8000-0000000000a0",
      title: "Panel",
      srql_query: "in:devices",
      visual_type: type,
      data_binding: binding,
      display_config: display,
      visual_config: %{}
    }

    MobilePanelJSON.panel(panel, result, nil, ~U[2026-06-12 12:00:00Z])
  end
end
