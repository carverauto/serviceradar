defmodule ServiceRadarWebNGWeb.EventLive.AnomalySummaryTimezoneTest do
  @moduledoc """
  The anomaly finding summary is a function component. It only receives the
  assigns listed in its `attr` declarations, so reading `@current_scope` there
  crashes the LiveView as soon as metric panels load.
  """

  use ExUnit.Case, async: true

  @moduletag :db_free

  @show_ex Path.expand("../../../../lib/serviceradar_web_ng_web/live/event_live/show.ex", __DIR__)

  test "anomaly_detection_summary takes timezone explicitly and does not read current_scope" do
    source = File.read!(@show_ex)

    [callsite] = Regex.run(~r/<\.anomaly_detection_summary\b.*?\/>/s, source)
    assert callsite =~ "timezone={@current_scope.user.timezone}"

    [summary] = Regex.run(~r/defp anomaly_detection_summary.*?\n  end/s, source)
    refute summary =~ "@current_scope"
    [chart] = Regex.run(~r/<AnomalyChart\.chart\b.*?\/>/s, summary)
    assert chart =~ "timezone={@timezone}"
  end
end
