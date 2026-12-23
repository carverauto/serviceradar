defmodule ServiceRadarWebNG.Dashboards.AuthoredPreviewTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards

  @moduletag :db_free

  defmodule EchoSRQL do
    @moduledoc false
    def query(query, _opts), do: {:ok, %{"results" => [%{"query" => query}]}}
  end

  defp bounded(query) do
    {:ok, %{query: bounded}} = Dashboards.preview_authored_query(nil, query, srql_module: EchoSRQL, limit: 5)
    bounded
  end

  test "a bare word that names a time field is no time range, so the default range is added" do
    assert bounded("in:logs time") == "in:logs time time:last_24h limit:5"
    assert bounded("in:devices first_seen") == "in:devices first_seen time:last_24h limit:5"
  end

  test "a query's own time range is kept and replaces the default" do
    assert bounded("in:devices first_seen:last_7d limit:50") == "in:devices first_seen:last_7d limit:5"
    assert bounded("in:logs TIME:last_1h") == "in:logs TIME:last_1h limit:5"
  end
end
