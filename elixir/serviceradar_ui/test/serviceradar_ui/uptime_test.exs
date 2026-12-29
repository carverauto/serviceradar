defmodule ServiceRadarUI.Charts.UptimeTest do
  use ExUnit.Case, async: true
  use ServiceRadarUI

  import Phoenix.Component
  import Phoenix.LiveViewTest

  test "partial edge buckets use their own durations and retain status and tooltip metadata" do
    html = render_component(&pair/1, segments: segments())
    document = LazyHTML.from_fragment(html)
    bar = LazyHTML.query(document, "#first")
    rects = LazyHTML.query(bar, "rect")

    assert html =~ ~s(viewBox="0 0 2.0 1")
    assert html =~ ~s(preserveAspectRatio="none")
    assert LazyHTML.attribute(bar, "height") == ["20"]
    assert LazyHTML.attribute(rects, "x") == ["0", "0.25", "1.25"]
    assert LazyHTML.attribute(rects, "width") == ["0.25", "1.0", "0.75"]
    assert LazyHTML.attribute(rects, "data-bucket-start") == Enum.map(segments(), & &1.timestamp)
    assert LazyHTML.attribute(rects, "title") == Enum.map(segments(), & &1.title)

    for {class, fill, bucket} <-
          Enum.zip([
            ~w(fill-emerald-500 fill-red-500 fill-sr-line-strong),
            [
              "var(--color-emerald-500, oklch(69.6% 0.17 162.48))",
              "var(--color-red-500, oklch(63.7% 0.237 25.331))",
              "var(--sr-color-line-strong)"
            ],
            segments()
          ]) do
      rect = LazyHTML.query(bar, "rect.#{class}")
      assert LazyHTML.attribute(rect, "fill") == [fill]
      assert LazyHTML.attribute(rect, "data-availability-status") == [to_string(bucket.status)]
      assert rect |> LazyHTML.query("title") |> LazyHTML.text() == bucket.title
    end

    separators = LazyHTML.query(bar, "line[vector-effect=non-scaling-stroke]")
    assert LazyHTML.attribute(separators, "x1") == ["0.25", "1.25"]
    assert LazyHTML.attribute(separators, "x2") == ["0.25", "1.25"]
  end

  test "each instance has its own accessible name, id and bucket order" do
    html = render_component(&pair/1, segments: segments())
    document = LazyHTML.from_fragment(html)

    assert document |> LazyHTML.query("svg[role=img]") |> LazyHTML.attribute("id") ==
             ["first", "second"]

    for {id, name, order} <- [
          {"first", "First link", ~w(online offline unknown)},
          {"second", "Second link", ~w(unknown offline online)}
        ] do
      bar = LazyHTML.query(document, "##{id}")
      assert LazyHTML.attribute(bar, "aria-label") == [name]
      assert document |> LazyHTML.query("##{id} > title") |> LazyHTML.text() == name

      assert bar |> LazyHTML.query("rect") |> LazyHTML.attribute("data-availability-status") ==
               order
    end
  end

  defp pair(assigns) do
    ~H"""
    <.uptime_bar id="first" label="First link" segments={@segments} />
    <.uptime_bar id="second" label="Second link" segments={Enum.reverse(@segments)} />
    """
  end

  defp segments do
    [
      %{width: 0.25, status: :online, timestamp: "1999-06-15T00:45:00Z", title: "Online"},
      %{
        width: 1.0,
        status: :offline,
        timestamp: "1999-06-15T01:00:00Z",
        title: "Offline (5 min down)"
      },
      %{
        width: 0.75,
        status: :unknown,
        timestamp: "1999-06-15T02:00:00Z",
        title: "No observations"
      }
    ]
  end
end
