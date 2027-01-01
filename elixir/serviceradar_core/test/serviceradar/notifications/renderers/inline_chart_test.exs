defmodule ServiceRadar.Notifications.Renderers.InlineChartTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Notifications.Renderer
  alias ServiceRadar.Notifications.Renderers.InlineChart

  test "render_svg embeds inline SVG trend line, threshold, and escapes XSS labels" do
    svg =
      InlineChart.render_svg(
        [%{value: -19.2}, %{value: -23.5}, %{value: -28.1}],
        title: "Optical RX <script>alert(1)</script>",
        unit: "dBm",
        threshold: -24.0
      )

    assert svg =~ "<svg"
    assert svg =~ "<polyline"
    assert svg =~ "stroke-dasharray"
    assert svg =~ "&lt;script&gt;"
    refute svg =~ "<script>"
  end

  test "render_syslog_context highlights matched lines and escapes HTML" do
    html =
      InlineChart.render_syslog_context([
        %{timestamp: "2026-11-01T12:00:00Z", message: "BGP hold timer tick", matched: false},
        %{timestamp: "2026-11-01T12:00:05Z", message: "BGP reset <img src=x>", matched: true}
      ])

    assert html =~ "#fef3c7"
    assert html =~ "&lt;img src=x&gt;"
    refute html =~ "<img"
  end

  test "production Renderer.render populates inline SVG metric trend and syslog context on HTML alerts" do
    alert_snapshot = %{
      "id" => "alert-01",
      "title" => "Optical RX Low <script>bad()</script>",
      "severity" => "critical",
      "metric_name" => "opticalRxPower",
      "unit" => "dBm",
      "threshold_value" => -22.0,
      "metric_series" => [%{value: -18.5}, %{value: -21.0}, %{value: -25.4}],
      "syslog_context" => [
        %{
          "timestamp" => "2026-11-01T12:00:00Z",
          "message" => "DOM monitor poll",
          "matched" => false
        },
        %{
          "timestamp" => "2026-11-01T12:00:05Z",
          "message" => "Optical RX threshold breach",
          "matched" => true
        }
      ]
    }

    template = %{
      format: :html,
      subject_template: "Alert: {{ alert.title }}",
      body_template: "<p>{{ alert.title }}</p>"
    }

    assert {:ok, rendered} =
             Renderer.render(alert_snapshot, template, :html,
               supported_formats: [:html],
               include_action_links?: false
             )

    html = rendered.payload["html"]
    assert html =~ "serviceradar-metric-chart"
    assert html =~ "<svg"
    assert html =~ "<polyline"
    assert html =~ "threshold -22.00 dBm"
    assert html =~ "serviceradar-syslog-context"
    assert html =~ "Optical RX threshold breach"
    assert html =~ "&lt;script&gt;bad()&lt;/script&gt;"
    refute html =~ "<script>bad()</script>"
  end
end
