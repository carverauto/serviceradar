defmodule ServiceRadarWebNG.Dashboards.QueryTokensTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.QueryTokens

  @moduletag :db_free

  test "put_time replaces the range, wherever and however it is written" do
    for query <- [
          "in:devices time:last_7d site:SITE01",
          "in:devices site:SITE01 TIME:last_7d",
          "in:devices timeframe:last_7d site:SITE01 time:last_1h",
          "in:devices time:[2026-06-01T00:00:00Z, 2026-06-02T00:00:00Z] site:SITE01",
          ~s(in:devices time:"last_7d" site:SITE01),
          "in:devices site:SITE01"
        ] do
      assert QueryTokens.put_time(query, "last_6h") == "in:devices site:SITE01 time:last_6h"
    end
  end

  test "filters are read as filters of the rows, not as part of an aggregate" do
    filters = [~s(site:"SITE 01"), "online:true"]

    for {query, filtered} <- [
          {"in:devices", ~s(in:devices site:"SITE 01" online:true)},
          {~s(limit:5 in:devices stats:count(\) as n by site),
           ~s(limit:5 in:devices site:"SITE 01" online:true stats:count(\) as n by site)}
        ] do
      assert QueryTokens.put_filters(query, filters) == filtered
    end
  end

  test "a query with a time range of its own is told from one with a bucket size" do
    for query <- ["in:logs time:last_7d", "in:logs timeframe:last_7d", "in:devices first_seen:last_7d"] do
      assert QueryTokens.timed?(query)
    end

    refute QueryTokens.timed?("in:logs stats:count(\) as n by time:5m")
    refute QueryTokens.timed?(~s(in:logs message:"at time:last_7d"))
  end

  test "put_time leaves values and bucket sizes that look like a range alone" do
    for query <- [
          ~s(in:logs message:"at time:last_7d ok"),
          ~s(in:logs message:'say \\' time:last_7d'),
          ~s(in:logs message:"\u0301 time:last_7d"),
          "in:logs message:(a, time:last_7d)",
          ~s(in:logs stats:"count(\) as n by time:5m"),
          "in:logs stats:count() as n by time:5m",
          "in:logs observed_time:last_7d",
          "in:logs sort:time:desc",
          "in:logs stats:avg(latency) as time",
          "in:logs time timeframe"
        ] do
      assert QueryTokens.put_time(query, "last_6h") == query <> " time:last_6h"
    end
  end

  test "key is the lower-case part before the first colon, and nil for a bare word" do
    assert QueryTokens.key("TIME:last_7d") == "time"
    assert QueryTokens.key("sort:time:desc") == "sort"
    assert QueryTokens.key("time") == nil
    assert QueryTokens.key("first_seen") == nil
  end
end
