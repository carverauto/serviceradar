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

  defp show(type, result, display \\ %{}, fields \\ [])

  defp show(type, rows, display, fields) when is_list(rows) do
    inferred = Enum.reject(Visuals.infer_fields(rows), fn field -> Enum.any?(fields, &(&1.name == field.name)) end)
    show(type, {:ok, %{rows: rows, fields: fields ++ inferred}}, display, [])
  end

  defp show(type, result, display, _fields) do
    panel = %DashboardPanel{
      id: "00000000-0000-4000-8000-0000000000a0",
      title: "Panel",
      srql_query: "in:devices",
      visual_type: type,
      data_binding: %{},
      display_config: display,
      visual_config: %{}
    }

    MobilePanelJSON.panel(panel, result, nil, ~U[2026-06-12 12:00:00Z])
  end
end
