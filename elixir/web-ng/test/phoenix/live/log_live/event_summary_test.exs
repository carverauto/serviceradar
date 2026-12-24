defmodule ServiceRadarWebNGWeb.LogLive.EventSummaryTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.LogLive.EventSummary

  @moduletag :db_free

  test "counts the absolute range the query lists, not the last seven days" do
    query = "in:events time:[2032-03-01T00:00:00Z,2032-03-08T00:00:00Z] sort:time:desc limit:20"

    sql_query = fn sql, params ->
      assert params == [~U[2032-03-01 00:00:00Z], ~U[2032-03-08 00:00:00Z], 21_600]
      # Hours the short-retention rollup no longer holds come from raw events.
      assert sql =~ "rollup_start >= rollup_end OR time < rollup_start OR time >= rollup_end"

      {:ok,
       %{rows: [[~U[2032-03-02 00:00:00Z], 5, 40], [~U[2032-03-02 00:00:00Z], 6, 2], [~U[2032-03-07 18:00:00Z], 3, 9]]}}
    end

    summary = EventSummary.load(query, query: sql_query)

    assert summary.critical == 42
    assert summary.medium == 9
    assert summary.total == 51
    assert summary.time == "[2032-03-01T00:00:00Z,2032-03-08T00:00:00Z]"
  end

  test "a relative window is counted and carried as written" do
    {time, start_at, end_at} = EventSummary.window("in:events severity:High time:last_30d")

    assert time == "last_30d"
    assert DateTime.diff(end_at, start_at) == 30 * 86_400
  end

  describe "window/2 resolves every form SRQL accepts" do
    @now ~U[2032-03-10 15:30:45Z]

    defp bounds(query), do: EventSummary.window(query, @now)

    test "relative tokens are case-insensitive and accept every unit spelling" do
      for {token, seconds} <- [
            {"LAST_24H", 86_400},
            {"last_15m", 900},
            {"last_2hours", 7200},
            {"last-3-days", 3 * 86_400},
            {"last_90d", 90 * 86_400},
            {"30min", 1800},
            {"last_0d", 0},
            {"Last_1Min", 60}
          ] do
        assert {^token, start_at, end_at} = bounds("in:events time:#{token}")
        assert end_at == @now
        assert DateTime.diff(end_at, start_at) == seconds
      end
    end

    test "a quoted spelled-out duration is carried as written" do
      assert {"last 2 days", start_at, end_at} = bounds(~s(in:events time:"last 2 days"))
      assert DateTime.diff(end_at, start_at) == 2 * 86_400
    end

    test "today runs from UTC midnight to now" do
      assert {"today", ~U[2032-03-10 00:00:00Z], @now} = bounds("in:events time:today")
      assert {"TODAY", ~U[2032-03-10 00:00:00Z], @now} = bounds("in:events time:TODAY")
    end

    test "yesterday is the previous UTC day" do
      assert {"yesterday", ~U[2032-03-09 00:00:00Z], ~U[2032-03-10 00:00:00Z]} = bounds("in:events time:yesterday")
    end

    test "an open-ended range runs to now" do
      assert {"[2032-03-05T00:00:00Z,]", ~U[2032-03-05 00:00:00Z], @now} =
               bounds("in:events time:[2032-03-05T00:00:00Z,]")
    end

    test "an open-start range reaches back ninety days" do
      assert {"[,2032-03-05T00:00:00Z]", start_at, ~U[2032-03-05 00:00:00Z]} =
               bounds("in:events time:[,2032-03-05T00:00:00Z]")

      assert DateTime.diff(~U[2032-03-05 00:00:00Z], start_at) == 90 * 86_400
    end

    test "a bracketed range accepts the space-separated UTC literal" do
      assert {_time, ~U[2032-03-01 00:00:00Z], ~U[2032-03-02 12:00:00Z]} =
               bounds("in:events time:[2032-03-01 00:00:00,2032-03-02 12:00:00]")
    end

    test "tokens SRQL rejects count the last seven days" do
      rejected = [
        "last_5x",
        "soon",
        "[,]",
        "[garbage,2032-03-05T00:00:00Z]",
        "last_99999999d",
        "[2032-03-11T00:00:00Z,]",
        "last_1y",
        "last_365d",
        "last_91d",
        "[2031-12-01T00:00:00Z,2032-03-10T00:00:00Z]"
      ]

      for token <- rejected do
        assert {"last_7d", start_at, end_at} = bounds("in:events time:#{token}")
        assert end_at == @now
        assert DateTime.diff(end_at, start_at) == 7 * 86_400
      end
    end
  end

  test "a card link quotes a window token that contains spaces" do
    assert EventSummary.severity_query("High", "last 2 days") ==
             ~s(in:events severity:High time:"last 2 days" sort:time:desc)
  end

  test "a query without a usable time counts the last seven days" do
    for query <- [nil, "in:events sort:time:desc", "in:events time:[2032-03-08T00:00:00Z,2032-03-01T00:00:00Z]"] do
      {time, start_at, end_at} = EventSummary.window(query)

      assert time == "last_7d"
      assert DateTime.diff(end_at, start_at) == 7 * 86_400
    end
  end

  test "a card links to the window it counted" do
    assert EventSummary.severity_query("Critical", "[2032-03-01T00:00:00Z,2032-03-08T00:00:00Z]") ==
             "in:events severity:Critical time:[2032-03-01T00:00:00Z,2032-03-08T00:00:00Z] sort:time:desc"

    assert EventSummary.severity_query("High", "last_7d") == "in:events severity:High time:last_7d sort:time:desc"
  end

  test "a failed load shows empty cards that still link to the counted window" do
    summary = EventSummary.load("in:events time:last_24h", query: fn _sql, _params -> {:error, :query_failed} end)

    assert summary == %{EventSummary.empty() | time: "last_24h"}
  end

  describe "camera presets and time-window rewriting" do
    test "effective_list_time/1 reports implicit last_1h when no explicit time token is present" do
      assert EventSummary.effective_list_time("in:events log_provider:axis-camera") == "last_1h"
      assert EventSummary.effective_list_time("in:events log_provider:axis-camera time:last_7d") == "last_7d"
    end

    test "replace_time_window/2 updates or inserts time while preserving existing filters and sort" do
      assert EventSummary.replace_time_window("in:events log_provider:axis-camera", "last_24h") ==
               "in:events log_provider:axis-camera time:last_24h"

      assert EventSummary.replace_time_window(
               "in:events log_provider:axis-camera time:last_1h sort:time:desc limit:50",
               "last_7d"
             ) == "in:events log_provider:axis-camera time:last_7d sort:time:desc limit:50"

      assert EventSummary.replace_time_window(~s(in:events time:"last 2 days" severity:High), "last_24h") ==
               "in:events severity:High time:last_24h"
    end

    test "camera_events_query/2 defaults to last_24h and preserves explicit time windows from an existing query" do
      assert EventSummary.camera_events_query(:all_camera) ==
               "in:events event_type:ip_camera time:last_24h sort:time:desc"

      assert EventSummary.camera_events_query(:axis_vapix, "in:events event_type:ip_camera") ==
               "in:events log_provider:axis-camera log_name:vapix_events time:last_24h sort:time:desc"

      assert EventSummary.camera_events_query(:axis_mqtt, "in:events time:last_7d") ==
               "in:events log_provider:axis-camera log_name:mqtt_events time:last_7d sort:time:desc"
    end

    test "device_events_query/2 scopes to device_uid and falls back to all camera events when blank" do
      assert EventSummary.device_events_query("sr:cam-01", "last_24h") ==
               "in:events device_uid:sr:cam-01 time:last_24h sort:time:desc"

      assert EventSummary.device_events_query(nil, "last_24h") ==
               "in:events event_type:ip_camera time:last_24h sort:time:desc"
    end

    test "active_camera_preset/1 distinguishes all camera, VAPIX, MQTT, and unrelated queries" do
      assert EventSummary.active_camera_preset("in:events event_type:ip_camera") == :all_camera
      assert EventSummary.active_camera_preset("in:events log_provider:axis-camera") == :all_camera

      assert EventSummary.active_camera_preset("in:events log_provider:axis-camera log_name:vapix_events") ==
               :axis_vapix

      assert EventSummary.active_camera_preset("in:events log_provider:axis-camera log_name:mqtt_events") == :axis_mqtt
      assert EventSummary.active_camera_preset("in:events severity:High") == nil
    end

    test "quoted values and stats group-by buckets are never mistaken for the time filter" do
      assert EventSummary.replace_time_window(~s(in:events message:"rate limit: exceeded"), "last_24h") ==
               ~s(in:events message:"rate limit: exceeded" time:last_24h)

      assert EventSummary.replace_time_window(~s(in:events message:"x time:last_1h" time:last_1h), "last_7d") ==
               ~s(in:events message:"x time:last_1h" time:last_7d)

      assert EventSummary.replace_time_window(~s[in:events stats:"count() as n by time:5m"], "last_24h") ==
               ~s[in:events time:last_24h stats:"count() as n by time:5m"]

      assert EventSummary.replace_time_window("in:events time:last_1h stats:count() as n by time:5m", "last_7d") ==
               "in:events time:last_7d stats:count() as n by time:5m"

      assert EventSummary.explicit_time_token("in:events stats:count() as n by time:5m") == :none
      assert EventSummary.explicit_time_token(~s(in:events message:"time:last_7d")) == :none
    end

    test "the time filter is read and replaced under every spelling SRQL accepts" do
      for query <- ["in:events TIME:last_7d", "in:events timeFrame:last_7d", "in:events timeframe:last_7d"] do
        assert EventSummary.explicit_time_token(query) == {:ok, "last_7d"}
        assert EventSummary.effective_list_time(query) == "last_7d"
        assert EventSummary.replace_time_window(query, "last_24h") == "in:events time:last_24h"
      end

      assert EventSummary.explicit_time_token("in:events time:[2032-03-01 00:00:00,2032-03-02 12:00:00]") ==
               {:ok, "[2032-03-01 00:00:00,2032-03-02 12:00:00]"}

      assert {"last_7d", _start, _end} = EventSummary.window("in:events timeFrame:last_7d")
    end

    test "active_camera_preset/1 ignores negated filters and reads quoted values" do
      assert EventSummary.active_camera_preset("in:events !event_type:ip_camera") == nil
      assert EventSummary.active_camera_preset("in:events !log_provider:axis-camera") == nil
      assert EventSummary.active_camera_preset(~s(in:events event_type:"ip_camera")) == :all_camera

      assert EventSummary.active_camera_preset(~s(in:events log_provider:"axis-camera" log_name:"mqtt_events")) ==
               :axis_mqtt

      assert EventSummary.active_camera_preset(~s(in:events log_provider:axis-camera log_name:"vapix_events")) ==
               :axis_vapix
    end
  end
end
