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

  @containers ~w(p h1 h2 h3 h4 h5 h6 blockquote ul em strong del table thead tbody tr th td)
  @fenced_backtick_block ~r/\A[ ]{0,3}(`{3,})[^`\r\n]*\r?\n[\s\S]*?(?:^[ ]{0,3}\1`*[ \t]*(?:\r?\n|\z)|\z)/m
  @fenced_tilde_block ~r/\A[ ]{0,3}(~{3,})[^\r\n]*\r?\n[\s\S]*?(?:^[ ]{0,3}\1~*[ \t]*(?:\r?\n|\z)|\z)/m
  @code_span ~r/\A(`++)(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])+?(?<!`)\1(?!`)/
  @backtick_run ~r/\A`++/
  @html_comment ~r/\A<!--(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])*?-->/
  @html_cdata ~r/\A<!\[CDATA\[(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])*?\]\]>/
  @html_pi ~r/\A<\?(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])*?\?>/
  @html_decl ~r/\A<![A-Za-z][^>\r\n]*+>/
  @html_raw_element ~r"""
  \A<(script|style|textarea)\b(?:"[^"\r\n]*+"|'[^'\r\n]*+'|[^>"'\r\n]++)*>
  (?:(?!\r?\n\h*+\r?\n)[\s\S])*?<\/\1\h*+>
  """ix
  @html_close_tag ~r/\A<\/[A-Za-z][A-Za-z0-9-]*+[ \t\r\n]*+>/
  @html_open_tag ~r"""
  \A<[A-Za-z][A-Za-z0-9-]*+
  (?:(?:\s++|\/(?=[A-Za-z_:]))[A-Za-z_:][A-Za-z0-9_.:-]*+
    (?:\s*+=\s*+(?:"(?:(?!\r?\n\h*+\r?\n)[^"])*+"|'(?:(?!\r?\n\h*+\r?\n)[^'])*+'|[^\s"'=<>`]++))?
  )*+\s*+\/?+>
  """x
  @html_token_patterns [
    @html_comment,
    @html_cdata,
    @html_pi,
    @html_decl,
    @html_raw_element,
    @html_close_tag,
    @html_open_tag
  ]
  @uri_autolink ~r/\A<((?:https?:\/\/|mailto:|tel:)[^\x00-\x20<>]++)>/i
  @email_autolink ~r"""
  \A<(
    [a-zA-Z0-9.!\#$%&'*+\/=?^_`{|}~-]++
    @[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?
    (?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)++
  )>
  """x
  @plain_chunk ~r/\A[^\n<`\\]++/

  defp markdown_to_html(content) do
    {source, tokens} = protect_markdown(content)

    case EarmarkParser.as_ast(source, breaks: true, gfm_tables: true) do
      {:ok, nodes, _} -> {:safe, Enum.map(nodes, &render_node(&1, tokens, :prose))}
      {:error, _, _} -> Phoenix.HTML.html_escape(content)
    end
  end

  defp protect_markdown(content) do
    prefix = unique_token_prefix(content, 0)
    {chunks, tokens} = scan_markdown(content, true, prefix, [], %{})
    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), %{regex: ~r/#{prefix}\d+X/, entries: tokens}}
  end

  defp unique_token_prefix(content, n) do
    prefix = "SRMD#{n}T"
    if String.contains?(content, prefix), do: unique_token_prefix(content, n + 1), else: prefix
  end

  defp scan_markdown("", _line_start?, _prefix, acc, tokens), do: {acc, tokens}

  defp scan_markdown(rest, true, prefix, acc, tokens) do
    case match_fenced_code(rest) do
      nil -> scan_markdown_inline(rest, prefix, acc, tokens)
      block -> scan_markdown(drop_prefix(rest, block), true, prefix, [block | acc], tokens)
    end
  end

  defp scan_markdown(rest, false, prefix, acc, tokens), do: scan_markdown_inline(rest, prefix, acc, tokens)

  defp scan_markdown_inline(<<"\\\\", tail::binary>>, p, acc, t), do: scan_markdown(tail, false, p, ["\\\\" | acc], t)
  defp scan_markdown_inline(<<"\\`", tail::binary>>, p, acc, t), do: scan_markdown(tail, false, p, ["\\`" | acc], t)
  defp scan_markdown_inline(<<"\\", tail::binary>>, p, acc, t), do: scan_markdown(tail, false, p, ["\\" | acc], t)
  defp scan_markdown_inline(<<"\n", tail::binary>>, p, acc, t), do: scan_markdown(tail, true, p, ["\n" | acc], t)

  defp scan_markdown_inline(<<"`", _::binary>> = rest, prefix, acc, tokens) do
    chunk = run_match(@code_span, rest) || run_match(@backtick_run, rest)
    scan_markdown(drop_prefix(rest, chunk), String.ends_with?(chunk, "\n"), prefix, [chunk | acc], tokens)
  end

  defp scan_markdown_inline(<<"<", _::binary>> = rest, prefix, acc, tokens) do
    {raw, entry} = match_angle_token(rest)
    {acc, tokens} = put_token(entry, prefix, acc, tokens)
    scan_markdown(drop_prefix(rest, raw), String.ends_with?(raw, "\n"), prefix, acc, tokens)
  end

  defp scan_markdown_inline(rest, prefix, acc, tokens) do
    chunk = run_match(@plain_chunk, rest)
    scan_markdown(drop_prefix(rest, chunk), false, prefix, [chunk | acc], tokens)
  end

  defp put_token({:literal, raw} = entry, prefix, acc, tokens) do
    if String.contains?(raw, "\n") do
      ~r/\r?\n/
      |> Regex.split(raw, include_captures: true)
      |> Enum.with_index()
      |> Enum.reduce({acc, tokens}, &shield_literal_part(&1, &2, prefix))
    else
      put_entry(entry, prefix, acc, tokens)
    end
  end

  defp put_token(entry, prefix, acc, tokens), do: put_entry(entry, prefix, acc, tokens)

  defp shield_literal_part({sep, _}, {acc, tokens}, _prefix) when sep in ["\n", "\r\n"], do: {[sep | acc], tokens}
  defp shield_literal_part({line, 0}, {acc, tokens}, prefix), do: put_literal_chunk(line, prefix, acc, tokens)

  defp shield_literal_part({line, _}, {acc, tokens}, prefix) do
    [_, indent, body] = Regex.run(~r/\A([ \t]*+)([\s\S]*)\z/, line)
    acc = if indent == "", do: acc, else: [indent | acc]
    put_literal_chunk(body, prefix, acc, tokens)
  end

  defp put_literal_chunk("", _prefix, acc, tokens), do: {acc, tokens}
  defp put_literal_chunk(text, prefix, acc, tokens), do: put_entry({:literal, text}, prefix, acc, tokens)

  defp put_entry(entry, prefix, acc, tokens) do
    key = "#{prefix}#{map_size(tokens)}X"
    {[key | acc], Map.put(tokens, key, entry)}
  end

  defp match_fenced_code(<<first, _::binary>> = rest) when first in [?\s, ?`, ?~] do
    run_match(@fenced_backtick_block, rest) || run_match(@fenced_tilde_block, rest)
  end

  defp match_fenced_code(_), do: nil

  defp match_angle_token(rest) do
    case Enum.find_value(@html_token_patterns, &run_match(&1, rest)) do
      raw when is_binary(raw) -> {raw, {:literal, raw}}
      nil -> match_autolink_token(rest)
    end
  end

  defp match_autolink_token(rest) do
    case Regex.run(@uri_autolink, rest) do
      [raw, url] ->
        {raw, {:autolink, raw, url, url}}

      nil ->
        case Regex.run(@email_autolink, rest) do
          [raw, email] -> {raw, {:autolink, raw, "mailto:" <> email, email}}
          nil -> {"<", {:literal, "<"}}
        end
    end
  end

  defp drop_prefix(binary, prefix) do
    size = byte_size(prefix)
    binary_part(binary, size, byte_size(binary) - size)
  end

  defp run_match(regex, binary), do: List.first(Regex.run(regex, binary) || [])

  defp render_node(text, tokens, mode) when is_binary(text), do: render_text(text, tokens, mode)

  defp render_node({"pre", _, [{"code", _, lines, _}], _}, tokens, _mode) do
    ["<pre><code>", Enum.map(lines, &render_node(&1, tokens, :literal)), "\n</code></pre>"]
  end

  defp render_node({"code", _, children, _}, tokens, _mode) do
    ["<code>", Enum.map(children, &render_node(&1, tokens, :literal)), "</code>"]
  end

  defp render_node({"ol", attrs, children, _}, tokens, mode) do
    ["<ol", ordered_list_attributes(attrs), ">", Enum.map(children, &render_node(&1, tokens, mode)), "</ol>"]
  end

  defp render_node({"li", _, children, _}, tokens, mode) do
    ["<li>", render_list_item(children, tokens, mode), "</li>"]
  end

  defp render_node({tag, _, children, _}, tokens, mode) when tag in @containers do
    ["<", tag, ">", Enum.map(children, &render_node(&1, tokens, mode)), "</", tag, ">"]
  end

  defp render_node({tag, _, _, _}, _tokens, _mode) when tag in ["hr", "br"], do: ["<", tag, ">"]

  defp render_node({"a", attrs, children, _}, tokens, mode) do
    body = Enum.map(children, &render_node(&1, tokens, :in_link))
    if mode == :in_link, do: body, else: ["<a", link_attributes(attrs, "href", "#", tokens), ">", body, "</a>"]
  end

  defp render_node({"img", attrs, _, _}, tokens, _mode), do: ["<img", link_attributes(attrs, "src", "", tokens), ">"]
  defp render_node({_, _, children, _}, tokens, mode), do: Enum.map(children, &render_node(&1, tokens, mode))

  defp render_text(text, %{entries: entries}, _mode) when map_size(entries) == 0, do: Safe.to_iodata(text)

  defp render_text(text, tokens, mode) do
    tokens.regex
    |> Regex.split(text, include_captures: true)
    |> Enum.map(fn part ->
      case Map.fetch(tokens.entries, part) do
        {:ok, {:literal, raw}} ->
          Safe.to_iodata(raw)

        {:ok, {:autolink, _raw, href, label}} when mode == :prose ->
          ["<a", link_attributes([{"href", href}], "href", "#", tokens), ">", Safe.to_iodata(label), "</a>"]

        {:ok, {:autolink, raw, _href, _label}} ->
          Safe.to_iodata(raw)

        :error ->
          Safe.to_iodata(part)
      end
    end)
  end

  defp restore_tokens(text, %{entries: entries}) when map_size(entries) == 0, do: text

  defp restore_tokens(text, tokens) do
    Regex.replace(tokens.regex, text, fn key ->
      case Map.fetch(tokens.entries, key) do
        {:ok, {:literal, raw}} -> raw
        {:ok, {:autolink, raw, _href, _label}} -> raw
        :error -> key
      end
    end)
  end

  defp restore_url_tokens(text, tokens) do
    restored = text |> String.trim() |> restore_tokens(tokens)
    Regex.replace(~r/\A<([^<>\r\n]+)>\z/, restored, "\\1")
  end

  defp render_list_item([<<"[", mark, "] ", rest::binary>> | tail], tokens, mode) when mark in [?x, ?X, ?\s] do
    [task_checkbox(mark), Enum.map([rest | tail], &render_node(&1, tokens, mode))]
  end

  defp render_list_item([{"p", _, [<<"[", mark, "] ", rest::binary>> | p_tail], _} | tail], tokens, mode)
       when mark in [?x, ?X, ?\s] do
    [
      "<p>",
      task_checkbox(mark),
      Enum.map([rest | p_tail], &render_node(&1, tokens, mode)),
      "</p>",
      Enum.map(tail, &render_node(&1, tokens, mode))
    ]
  end

  defp render_list_item(children, tokens, mode), do: Enum.map(children, &render_node(&1, tokens, mode))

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

  defp link_attributes(attrs, key, fallback, tokens) do
    attrs = Map.new(attrs)
    url = restore_url_tokens(Map.get(attrs, key, ""), tokens)
    url = if String.trim(url) != "" and safe_markdown_url?(url), do: url, else: fallback

    attrs
    |> Map.take(if key == "href", do: ["title"], else: ["title", "alt"])
    |> Map.new(fn {name, text} -> {name, restore_tokens(text, tokens)} end)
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
