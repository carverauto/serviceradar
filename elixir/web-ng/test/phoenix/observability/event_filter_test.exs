defmodule ServiceRadarWebNGWeb.Observability.EventFilterTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Components.EventTypePicker
  alias ServiceRadarWebNGWeb.Observability.EventFilter

  @moduletag :db_free

  describe "EventFilter" do
    test "parses, rewrites, and clears log_name and log_provider tokens while preserving other SRQL tokens" do
      base = "in:events time:last_24h severity:High sort:time:desc limit:20"

      assert EventFilter.parse(base, "log_name") == :none
      assert EventFilter.trigger_label(base) == "All events"

      with_one = EventFilter.put(base, "log_name", ["vantage.pos.refund"])
      assert with_one == ~s|in:events time:last_24h severity:High sort:time:desc limit:20 log_name:"vantage.pos.refund"|
      assert EventFilter.selected_values(with_one, "log_name") == ["vantage.pos.refund"]
      assert EventFilter.trigger_label(with_one) == "vantage.pos.refund"

      with_two = EventFilter.put(with_one, "log_name", ["vantage.pos.refund", "falco.logs"])

      assert with_two ==
               ~s|in:events time:last_24h severity:High sort:time:desc limit:20 log_name:("vantage.pos.refund","falco.logs")|

      assert EventFilter.selected_values(with_two, "log_name") == ["vantage.pos.refund", "falco.logs"]
      assert EventFilter.trigger_label(with_two) == "2 event filters"

      with_both = EventFilter.put(with_two, "log_provider", ["vantage_pos"])
      assert EventFilter.selected_values(with_both, "log_provider") == ["vantage_pos"]
      assert EventFilter.trigger_label(with_both) == "3 event filters"

      cleared = EventFilter.strip_all(with_both)
      assert cleared == base
      assert EventFilter.trigger_label(cleared) == "All events"
    end

    test "wraps values containing wildcards in list syntax to keep exact matching" do
      q = EventFilter.put("in:events time:last_24h", "log_name", ["foo%bar"])
      assert q == ~s|in:events time:last_24h log_name:("foo%bar")|
      assert EventFilter.selected_values(q, "log_name") == ["foo%bar"]
    end
  end

  describe "EventTypePicker.facet_query/3" do
    test "builds time-scoped SRQL stats aggregation queries for log_name and log_provider" do
      assert EventTypePicker.facet_query("log_name", "last_24h", "") ==
               ~s|in:events time:last_24h stats:"count() as total by log_name" sort:total:desc limit:50|

      assert EventTypePicker.facet_query("log_provider", "last_7d", "vantage") ==
               ~s|in:events time:last_7d log_provider:"%vantage%" stats:"count() as total by log_provider" sort:total:desc limit:50|
    end
  end
end
