defmodule ServiceRadarWebNGWeb.LogLive.AlertsTableTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.AlertsTable

  @moduletag :db_free

  test "inactive evaluation explains why the table is empty" do
    html =
      render_component(&AlertsTable.alerts_table/1,
        id: "alerts",
        alerts: [],
        alert_evaluation_mode: :disabled,
        timezone: "Etc/UTC"
      )

    assert html =~ ~s(data-testid="alerts-table-not-activated")
    assert html =~ "Alert evaluation is not activated (disabled)."
    refute html =~ "No alerts found."
  end

  test "active evaluation with no rows says none were found" do
    html =
      render_component(&AlertsTable.alerts_table/1,
        id: "alerts",
        alerts: [],
        alert_evaluation_mode: :active,
        timezone: "Etc/UTC"
      )

    assert html =~ "No alerts found."
    refute html =~ "alerts-table-not-activated"
  end

  test "a selected row links to the alert and shows its severity, status, and title" do
    html =
      render_component(&AlertsTable.alerts_table/1,
        id: "alerts",
        alert_evaluation_mode: :active,
        timezone: "Etc/UTC",
        selectable?: true,
        selection: MapSet.new(["alert-01"]),
        alerts: [
          %{
            "id" => "alert-01",
            "title" => "Packet loss on the edge link",
            "severity" => "critical",
            "status" => "acknowledged",
            "triggered_at" => "2026-08-30T18:00:00Z"
          }
        ]
      )

    doc = LazyHTML.from_fragment(html)

    assert html =~ ~s(id="alerts-row-0")
    assert html =~ "/alerts/alert-01"
    assert html =~ "critical"
    assert html =~ "Acknowledged"

    title_cell = LazyHTML.query(doc, "#alerts-row-0 td[title]")
    assert title_cell |> LazyHTML.text() |> String.trim() == "Packet loss on the edge link"

    row_checkbox = LazyHTML.query(doc, ~s(#alerts-select-0[aria-label="Select alert alert-01"]))
    assert Enum.count(row_checkbox) == 1
    assert Enum.count(LazyHTML.query(doc, "#alerts-select-0[checked]")) == 1
  end
end
