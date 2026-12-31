defmodule ServiceRadar.Notifications.Renderers.InlineChartTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Notifications.Renderers.Content
  alias ServiceRadar.Notifications.Renderers.Html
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

  test "Html renderer includes metric chart and syslog context when supplied" do
    content = %Content{
      payload_format: :html,
      subject: "BGP Alert",
      body: "<p>Optical threshold breached.</p>",
      metric_series: [-18.0, -25.0],
      metric_chart_opts: [title: "RX Power", unit: "dBm", threshold: -22.0],
      syslog_context: [%{timestamp: "12:00:05Z", message: "BGP session reset", matched: true}]
    }

    rendered = Html.render(content)
    assert rendered["html"] =~ "serviceradar-metric-chart"
    assert rendered["html"] =~ "serviceradar-syslog-context"
    assert rendered["html"] =~ "BGP session reset"
  end
end
