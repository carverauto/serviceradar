defmodule ServiceRadarWebNGWeb.LogLive.LogSummaryTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.LogLive.LogSummary

  @moduletag :db_free

  @severity_numbers %{
    "Fatal" => "21,22,23,24",
    "Error" => "17,18,19,20",
    "Warning" => "13,14,15,16",
    "Info" => "9,10,11,12",
    "Debug" => "1,2,3,4,5,6,7,8"
  }

  test "level cards show counts, shares, and severity drill-downs" do
    doc =
      render_summary(%{total: 10, fatal: 2, error: 3, warning: 1, info: 4, debug: 0})

    assert doc |> LazyHTML.query("#logs-level-summary") |> Enum.count() == 1
    assert header_total(doc) == "10 total (24h)"

    assert cards(doc) == [
             {"Fatal", "20%", "2"},
             {"Error", "30%", "3"},
             {"Warning", "10%", "1"},
             {"Info", "40%", "4"},
             {"Debug", "0%", "0"}
           ]

    for {label, numbers} <- @severity_numbers do
      query = doc |> card(label) |> drill_down_query()

      assert query =~ ~r/^in:logs /
      assert query =~ "severity_number:(#{numbers}) "
      assert query =~ " time:last_24h sort:timestamp:desc"
    end

    assert doc |> card("Fatal") |> drill_down_query() =~ "severity:(fatal,emergency,alert,"
    assert doc |> card("Error") |> drill_down_query() =~ "severity:(error,err,critical,"
    assert doc |> card("Warning") |> drill_down_query() =~ "severity:(warning,warn,"

    assert doc |> card("Info") |> drill_down_query() =~
             "severity:(info,information,informational,notice,"

    assert doc |> card("Debug") |> drill_down_query() =~ "severity:(debug,trace,"

    assert link_href(doc, "All Logs") == "/observability/logs"

    errors_query = doc |> link("Errors Only") |> drill_down_query()
    assert errors_query =~ "severity_number:(21,22,23,24,17,18,19,20) "
    assert errors_query =~ "severity:(fatal,emergency,alert,"
  end

  test "an empty window shows zero shares on every card" do
    doc =
      render_summary(%{total: 0, fatal: 0, error: 0, warning: 0, info: 0, debug: 0})

    assert header_total(doc) == "0 total (24h)"

    assert cards(doc) == [
             {"Fatal", "0%", "0"},
             {"Error", "0%", "0"},
             {"Warning", "0%", "0"},
             {"Info", "0%", "0"},
             {"Debug", "0%", "0"}
           ]
  end

  defp render_summary(summary) do
    html = render_component(&LogSummary.log_summary/1, summary: summary, service_scope: nil)
    LazyHTML.from_fragment(html)
  end

  defp header_total(doc) do
    doc
    |> LazyHTML.query("#logs-level-summary > div:first-child .tabular-nums")
    |> LazyHTML.text()
    |> squish()
  end

  defp cards(doc) do
    doc
    |> LazyHTML.query("#logs-level-summary .grid > a")
    |> Enum.map(fn card ->
      [label, pct] =
        card
        |> LazyHTML.query("div:first-child > span")
        |> Enum.map(&squish(LazyHTML.text(&1)))

      count = card |> LazyHTML.query("div.text-xl") |> LazyHTML.text() |> squish()
      {label, pct, count}
    end)
  end

  defp card(doc, label) do
    doc
    |> LazyHTML.query("#logs-level-summary .grid > a")
    |> Enum.filter(fn card ->
      label_text =
        card |> LazyHTML.query("div:first-child > span:first-child") |> LazyHTML.text()

      squish(label_text) == label
    end)
    |> single()
  end

  defp link(doc, text) do
    doc
    |> LazyHTML.query("#logs-level-summary a")
    |> Enum.filter(&(&1 |> LazyHTML.text() |> squish() == text))
    |> single()
  end

  defp link_href(doc, text), do: doc |> link(text) |> href()

  defp drill_down_query(link) do
    %URI{path: "/observability/logs", query: query} = link |> href() |> URI.parse()
    %{"q" => q} = URI.decode_query(query)
    q
  end

  defp href(node) do
    [href] = LazyHTML.attribute(node, "href")
    href
  end

  defp single([node]), do: node

  defp squish(text), do: text |> String.split() |> Enum.join(" ")
end
