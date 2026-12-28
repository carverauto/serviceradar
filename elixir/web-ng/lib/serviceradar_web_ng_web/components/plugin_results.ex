defmodule ServiceRadarWebNGWeb.PluginResults do
  @moduledoc false

  use Phoenix.Component

  import ServiceRadarWebNGWeb.UIComponents

  alias Phoenix.HTML.Safe

  require Logger

  attr :display, :list, default: []
  attr :fallback, :map, default: %{}

  def plugin_results(assigns) do
    assigns = assign(assigns, :display, normalize_display(assigns.display))

    ~H"""
    <div class="space-y-4">
      <div :if={@display == []} class="text-xs text-sr-muted">
        No custom display instructions found for this result.
      </div>

      <div :if={@display != []} class="grid grid-cols-1 lg:grid-cols-2 gap-4">
        <%= for instruction <- @display do %>
          <div class={widget_container_class(instruction)}>
            {render_widget(instruction)}
          </div>
        <% end %>
      </div>
    </div>
    """
  end

  defp normalize_display(display) when is_list(display) do
    display
    |> Enum.reduce([], fn item, acc ->
      cond do
        is_map(item) and supported_widget?(item) ->
          [stringify_keys(item) | acc]

        is_map(item) ->
          Logger.warning("Unsupported plugin widget: #{inspect(Map.get(item, "widget") || Map.get(item, :widget))}")

          acc

        true ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  defp normalize_display(_), do: []

  defp supported_widget?(%{"widget" => widget}) when is_binary(widget), do: widget in supported_widgets()

  defp supported_widget?(%{widget: widget}) when is_binary(widget), do: widget in supported_widgets()

  defp supported_widget?(_), do: false

  defp supported_widgets do
    ["status_badge", "stat_card", "table", "markdown", "sparkline"]
  end

  defp widget_container_class(instruction) do
    layout = Map.get(instruction, "layout") || Map.get(instruction, :layout)

    base = "rounded-xl border border-sr-line bg-sr-surface p-4"

    case layout do
      "full" -> [base, "lg:col-span-2"]
      "half" -> base
      _ -> base
    end
  end

  defp render_widget(%{"widget" => "status_badge"} = data) do
    label = Map.get(data, "label") || "Status"
    status = Map.get(data, "status") || Map.get(data, "value") || "UNKNOWN"
    uptime = Map.get(data, "uptime")

    assigns = %{label: label, status: status, uptime: uptime}

    ~H"""
    <div class="flex items-center justify-between">
      <div>
        <div class="text-xs text-sr-muted">{@label}</div>
        <div class="text-sm font-semibold">{@status}</div>
      </div>
      <div class="flex items-center gap-2">
        <.ui_badge variant={status_variant(@status)} size="xs">{@status}</.ui_badge>
        <span :if={@uptime} class="text-xs text-sr-muted">{@uptime}</span>
      </div>
    </div>
    """
  end

  defp render_widget(%{"widget" => "stat_card"} = data) do
    label = Map.get(data, "label") || "Value"
    value = Map.get(data, "value") || "—"
    tone = Map.get(data, "tone") || Map.get(data, "color") || "neutral"

    assigns = %{label: label, value: value, tone: tone}

    ~H"""
    <div>
      <div class="text-xs text-sr-muted">{@label}</div>
      <div class={stat_value_class(@tone)}>{@value}</div>
    </div>
    """
  end

  defp render_widget(%{"widget" => "table"} = data) do
    rows = normalize_table_rows(data)

    assigns = assign(data, :rows, rows)

    ~H"""
    <div class="sr-ui-table-shell">
      <table class={ui_table_class(size: "sm", class: "w-full")}>
        <tbody>
          <%= for {key, value} <- @rows do %>
            <tr>
              <td class="text-xs font-semibold text-sr-muted">{key}</td>
              <td class="text-xs">{value}</td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end

  defp render_widget(%{"widget" => "markdown"} = data) do
    markdown(%{__changed__: nil, content: Map.get(data, "content") || ""})
  end

  defp render_widget(%{"widget" => "sparkline"} = data) do
    values = sparkline_numbers(Map.get(data, "data"))
    label = Map.get(data, "label") || "Trend"
    assigns = %{values: values, label: label}

    ~H"""
    <div>
      <div class="mb-2 text-xs text-sr-muted">{@label}</div>
      <ServiceRadarUI.Charts.sparkline
        values={@values}
        tone="brand"
        label={@label}
        class="h-8 w-full"
      />
    </div>
    """
  end

  defp render_widget(_), do: nil

  defp normalize_table_rows(%{"rows" => rows}) when is_list(rows) do
    rows
    |> Enum.map(fn
      %{"key" => key, "value" => value} -> {to_string(key), format_value(value)}
      %{:key => key, :value => value} -> {to_string(key), format_value(value)}
      _ -> {"", ""}
    end)
    |> Enum.reject(fn {key, _} -> key == "" end)
  end

  defp normalize_table_rows(%{"data" => data}) when is_map(data) do
    Enum.map(data, fn {key, value} -> {to_string(key), format_value(value)} end)
  end

  defp normalize_table_rows(_), do: []

  defp format_value(value) when is_binary(value), do: value
  defp format_value(value) when is_number(value), do: to_string(value)
  defp format_value(value) when is_boolean(value), do: to_string(value)
  defp format_value(value) when is_map(value), do: Jason.encode!(value)
  defp format_value(value) when is_list(value), do: Jason.encode!(value)
  defp format_value(value), do: inspect(value)

  defp sparkline_numbers(values) when is_list(values) do
    values
    |> Enum.map(&to_float/1)
    |> Enum.reject(&is_nil/1)
  end

  defp sparkline_numbers(_values), do: []

  defp to_float(value) when is_float(value), do: value
  defp to_float(value) when is_integer(value), do: value * 1.0

  defp to_float(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {num, ""} -> num
      _ -> nil
    end
  end

  defp to_float(_), do: nil

  attr :content, :string, required: true

  @doc "Renders Markdown using the same HTML and URL safety policy as plugin results."
  def markdown(assigns) do
    assigns = assign(assigns, :html, markdown_to_html(to_string(assigns.content || "")))

    ~H"""
    <div class="prose prose-sm max-w-none">
      {@html}
    </div>
    """
  end

  @containers ~w(p h1 h2 h3 h4 h5 h6 blockquote ul em strong del code table thead tbody tr th td)
  @autolink_escape_regex ~r/<(?!(?:https?:\/\/|mailto:|[a-z0-9._%+-]+@[a-z0-9-]+(?:\.[a-z0-9-]+)+>))/i

  defp markdown_to_html(content) do
    # Keep raw HTML literal. Parsing a verbatim block loses the original
    # attribute quoting. Protect ampersands first so code preserves entities.
    source = content |> String.replace("&", "&amp;") |> String.replace(@autolink_escape_regex, "&lt;")

    case EarmarkParser.as_ast(source, breaks: true, gfm_tables: true) do
      {:ok, nodes, _} -> {:safe, Enum.map(nodes, &render_node/1)}
      {:error, _, _} -> Phoenix.HTML.html_escape(content)
    end
  end

  defp literal(text), do: text |> String.replace("&lt;", "<") |> String.replace("&amp;", "&")

  defp render_node(text) when is_binary(text), do: Safe.to_iodata(literal(text))

  defp render_node({"pre", _, [{"code", _, lines, _}], _}) do
    ["<pre><code>", Enum.map(lines, &render_node/1), "\n</code></pre>"]
  end

  defp render_node({"ol", attrs, children, _}) do
    ["<ol", ordered_list_attributes(attrs), ">", Enum.map(children, &render_node/1), "</ol>"]
  end

  defp render_node({"li", _, children, _}) do
    ["<li>", render_list_item(children), "</li>"]
  end

  defp render_node({tag, _, children, _}) when tag in @containers do
    ["<", tag, ">", Enum.map(children, &render_node/1), "</", tag, ">"]
  end

  defp render_node({tag, _, _, _}) when tag in ["hr", "br"], do: ["<", tag, ">"]

  defp render_node({"a", attrs, children, _}) do
    ["<a", link_attributes(attrs, "href", "#"), ">", Enum.map(children, &render_node/1), "</a>"]
  end

  defp render_node({"img", attrs, _, _}), do: ["<img", link_attributes(attrs, "src", ""), ">"]
  defp render_node({_, _, children, _}), do: Enum.map(children, &render_node/1)

  defp render_list_item([<<"[", mark, "] ", rest::binary>> | tail]) when mark in [?x, ?X, ?\s] do
    [task_checkbox(mark), Enum.map([rest | tail], &render_node/1)]
  end

  defp render_list_item([{"p", _, [<<"[", mark, "] ", rest::binary>> | p_tail], _} | tail]) when mark in [?x, ?X, ?\s] do
    [
      "<p>",
      task_checkbox(mark),
      Enum.map([rest | p_tail], &render_node/1),
      "</p>",
      Enum.map(tail, &render_node/1)
    ]
  end

  defp render_list_item(children), do: Enum.map(children, &render_node/1)

  defp task_checkbox(?\s), do: ~s(<input type="checkbox" disabled> )
  defp task_checkbox(_), do: ~s(<input type="checkbox" disabled checked> )

  defp ordered_list_attributes(attrs) do
    attrs
    |> Map.new()
    |> Map.take(["start"])
    |> Map.filter(fn {"start", value} -> is_binary(value) and value =~ ~r/^\d+$/ end)
    |> Phoenix.HTML.attributes_escape()
    |> Safe.to_iodata()
  end

  defp link_attributes(attrs, key, fallback) do
    attrs = Map.new(attrs)
    url = literal(Map.get(attrs, key, ""))
    url = if String.trim(url) != "" and safe_markdown_url?(url), do: url, else: fallback

    attrs
    |> Map.take(if key == "href", do: ["title"], else: ["title", "alt"])
    |> Map.new(fn {name, text} -> {name, literal(text)} end)
    |> Map.put(key, url)
    |> Phoenix.HTML.attributes_escape()
    |> Safe.to_iodata()
  end

  defp safe_markdown_url?(url) when is_binary(url) do
    normalized =
      url
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/[\x00-\x20]+/u, "")

    cond do
      normalized == "" -> true
      String.starts_with?(normalized, "#") -> true
      String.starts_with?(normalized, "/") -> true
      String.starts_with?(normalized, "http://") -> true
      String.starts_with?(normalized, "https://") -> true
      String.starts_with?(normalized, "mailto:") -> true
      String.starts_with?(normalized, "tel:") -> true
      true -> false
    end
  end

  defp status_variant(status) do
    case String.upcase(to_string(status)) do
      "OK" -> "success"
      "WARNING" -> "warning"
      "CRITICAL" -> "error"
      "FAIL" -> "error"
      _ -> "ghost"
    end
  end

  defp stat_value_class(tone) do
    base = "text-2xl font-semibold"

    case tone do
      "success" -> [base, "text-success"]
      "warning" -> [base, "text-warning"]
      "error" -> [base, "text-error"]
      "info" -> [base, "text-info"]
      _ -> [base, "text-sr-ink"]
    end
  end

  defp stringify_keys(%{} = map) do
    Map.new(map, fn {key, value} -> {to_string(key), stringify_keys(value)} end)
  end

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value
end
