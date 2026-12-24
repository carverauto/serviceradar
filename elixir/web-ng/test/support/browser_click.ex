defmodule ServiceRadarWebNGWeb.BrowserClick do
  @moduledoc """
  Clicks on a button the way a browser delivers them.

  `Phoenix.LiveViewTest` sends an element's `phx-value-*` attributes and nothing else. In a
  browser the LiveView client then sets `"value"` to the element's own value, which for a
  button without a `value` attribute is the empty string. A value passed as `phx-value-value`
  therefore reaches the server in a LiveViewTest click and is lost in a real one.
  """

  @doc "The params a browser sends for a click on the one button `selector` matches in `html`."
  def params(html, selector) do
    [attributes] = html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.attributes()

    values = for {"phx-value-" <> key, value} <- attributes, into: %{}, do: {key, value}
    own_value = Enum.find_value(attributes, "", fn {name, value} -> name == "value" && value end)

    Map.put(values, "value", own_value)
  end

  @doc "Clicks a button in a running LiveView. The button must have no `value` attribute."
  def click(element), do: Phoenix.LiveViewTest.render_click(element, %{"value" => ""})
end
