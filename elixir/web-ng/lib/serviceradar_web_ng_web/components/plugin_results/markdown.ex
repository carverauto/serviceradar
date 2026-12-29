defmodule ServiceRadarWebNGWeb.PluginResults.Markdown do
  @moduledoc false

  alias Phoenix.HTML.Safe

  @containers ~w(p h1 h2 h3 h4 h5 h6 blockquote ul em strong del table thead tbody tr th td)
  @fenced_backtick_block ~r/\A[ ]{0,3}(`{3,})[^`\r\n]*\r?\n[\s\S]*?(?:^[ ]{0,3}\1`*[ \t]*(?:\r?\n|\z)|\z)/m
  @fenced_tilde_block ~r/\A[ ]{0,3}(~{3,})[^\r\n]*\r?\n[\s\S]*?(?:^[ ]{0,3}\1~*[ \t]*(?:\r?\n|\z)|\z)/m
  @code_span ~r/\A(`++)(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])+?(?<!`)\1(?!`)/
  @backtick_run ~r/\A`++/
  @line_break ~r/\r?\n/
  @quote_marker ~r/\A[ ]{0,3}>(?: )?/
  @comment_closer ~r/-->/
  @cdata_closer ~r/\]\]>/
  @pi_closer ~r/\?>/
  @raw_element_name ~r/\A<(script|style|textarea)(?=[\s\/>])/i
  @raw_closers %{
    "script" => ~r/<\/script[ \t]*+>/i,
    "style" => ~r/<\/style[ \t]*+>/i,
    "textarea" => ~r/<\/textarea[ \t]*+>/i
  }
  @html_decl ~r/\A<![A-Za-z][^>\r\n]*+>/
  @html_close_tag ~r/\A<\/[A-Za-z][A-Za-z0-9-]*+[ \t\r\n]*+>/
  @html_open_tag ~r"""
  \A<[A-Za-z][A-Za-z0-9-]*+
  (?:(?:\s++|\/(?=[A-Za-z_:]))[A-Za-z_:][A-Za-z0-9_.:-]*+
    (?:\s*+=\s*+(?:"(?:(?!\r?\n\h*+\r?\n)[^"])*+"|'(?:(?!\r?\n\h*+\r?\n)[^'])*+'|[^\s"'=<>`]++))?
  )*+\s*+\/?+>
  """x
  @uri_autolink ~r/\A<((?:https?:\/\/|mailto:|tel:)[^\x00-\x20<>]++)>/i
  @email_autolink ~r"""
  \A<(
    [a-zA-Z0-9.!\#$%&'*+\/=?^_`{|}~-]++
    @[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?
    (?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)++
  )>
  """x
  @plain_chunk ~r/\A[^\n<`\\]++/

  def to_html(content) when is_binary(content) do
    {source, tokens} = protect_markdown(content)

    case EarmarkParser.as_ast(source, breaks: true, gfm_tables: true) do
      {:ok, nodes, _} -> {:safe, Enum.map(nodes, &render_node(&1, tokens, :prose))}
      {:error, _, _} -> Phoenix.HTML.html_escape(content)
    end
  end

  defp protect_markdown(content) do
    prefix = unique_token_prefix(content, 0)
    {chunks, tokens} = scan_markdown(content, true, {prefix, 0, 0}, [], %{})
    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), %{regex: ~r/#{prefix}\d+X/, entries: tokens}}
  end

  defp unique_token_prefix(content, n) do
    prefix = "SRMD#{n}T"
    if String.contains?(content, prefix), do: unique_token_prefix(content, n + 1), else: prefix
  end

  defp scan_markdown("", _line_start?, _ctx, acc, tokens), do: {acc, tokens}

  defp scan_markdown(rest, true, {prefix, _quote_depth, _indent}, acc, tokens) do
    case match_fenced_code(rest) do
      nil ->
        {line_prefix, body, quote_depth, indent} = parse_line_prefix(rest, :infinity)
        acc = if line_prefix == "", do: acc, else: [line_prefix | acc]
        scan_markdown(body, false, {prefix, quote_depth, indent}, acc, tokens)

      block ->
        scan_markdown(drop_prefix(rest, block), true, {prefix, 0, 0}, [block | acc], tokens)
    end
  end

  defp scan_markdown(<<"\\\\", tail::binary>>, false, ctx, acc, tokens) do
    scan_markdown(tail, false, ctx, ["\\\\" | acc], tokens)
  end

  defp scan_markdown(<<"\\`", tail::binary>>, false, ctx, acc, tokens) do
    scan_markdown(tail, false, ctx, ["\\`" | acc], tokens)
  end

  defp scan_markdown(<<"\\", tail::binary>>, false, ctx, acc, tokens) do
    scan_markdown(tail, false, ctx, ["\\" | acc], tokens)
  end

  defp scan_markdown(<<"\n", tail::binary>>, false, {prefix, _, _}, acc, tokens) do
    scan_markdown(tail, true, {prefix, 0, 0}, ["\n" | acc], tokens)
  end

  defp scan_markdown(<<"`", _::binary>> = rest, false, ctx, acc, tokens) do
    chunk = run_match(@code_span, rest) || run_match(@backtick_run, rest)
    scan_markdown(drop_prefix(rest, chunk), String.ends_with?(chunk, "\n"), ctx, [chunk | acc], tokens)
  end

  defp scan_markdown(<<"<", _::binary>> = rest, false, {prefix, quote_depth, indent} = ctx, acc, tokens) do
    {raw, entry} = match_angle_token(rest, quote_depth, indent)
    {acc, tokens} = put_token(entry, prefix, quote_depth, acc, tokens)
    scan_markdown(drop_prefix(rest, raw), String.ends_with?(raw, "\n"), ctx, acc, tokens)
  end

  defp scan_markdown(rest, false, ctx, acc, tokens) do
    chunk = run_match(@plain_chunk, rest)
    scan_markdown(drop_prefix(rest, chunk), false, ctx, [chunk | acc], tokens)
  end

  defp match_fenced_code(<<first, _::binary>> = rest) when first in [?\s, ?`, ?~] do
    run_match(@fenced_backtick_block, rest) || run_match(@fenced_tilde_block, rest)
  end

  defp match_fenced_code(_), do: nil

  defp match_angle_token(rest, quote_depth, indent) do
    case match_html_token(rest, quote_depth, indent) do
      raw when is_binary(raw) -> {raw, {:literal, raw}}
      nil -> match_autolink_token(rest)
    end
  end

  defp match_html_token(<<"<!--", _::binary>> = rest, quote_depth, indent) do
    find_delimited_html(rest, 4, @comment_closer, quote_depth, indent)
  end

  defp match_html_token(<<"<![CDATA[", _::binary>> = rest, quote_depth, indent) do
    find_delimited_html(rest, 9, @cdata_closer, quote_depth, indent)
  end

  defp match_html_token(<<"<?", _::binary>> = rest, quote_depth, indent) do
    find_delimited_html(rest, 2, @pi_closer, quote_depth, indent)
  end

  defp match_html_token(rest, quote_depth, indent) do
    run_match(@html_decl, rest) ||
      run_match(@html_close_tag, rest) ||
      match_open_or_raw_element(rest, quote_depth, indent)
  end

  defp match_open_or_raw_element(rest, quote_depth, indent) do
    case match_open_tag(rest, quote_depth) do
      nil ->
        nil

      open_tag ->
        case Regex.run(@raw_element_name, open_tag) do
          [_, tag] ->
            closer = Map.fetch!(@raw_closers, String.downcase(tag))
            find_delimited_html(rest, byte_size(open_tag), closer, quote_depth, indent) || open_tag

          nil ->
            open_tag
        end
    end
  end

  defp match_open_tag(rest, 0), do: run_match(@html_open_tag, rest)

  defp match_open_tag(rest, quote_depth) do
    {first_line, sep, _tail} = split_first_line(rest)

    case run_match(@html_open_tag, first_line) do
      match when is_binary(match) ->
        match

      nil when sep == "" ->
        nil

      nil ->
        segments = collect_quote_paragraph(rest, quote_depth)
        stripped = segments |> Enum.map(&elem(&1, 0)) |> IO.iodata_to_binary()

        case run_match(@html_open_tag, stripped) do
          nil -> nil
          match -> binary_part(rest, 0, map_stripped_length(segments, byte_size(match), 0))
        end
    end
  end

  defp collect_quote_paragraph(rest, quote_depth) do
    {first_line, sep, tail} = split_first_line(rest)
    acc = if sep == "", do: [{first_line, 0}], else: [{sep, 0}, {first_line, 0}]
    collect_quote_lines(tail, quote_depth, acc)
  end

  defp collect_quote_lines("", _quote_depth, acc), do: Enum.reverse(acc)

  defp collect_quote_lines(rest, quote_depth, acc) do
    {line, sep, tail} = split_first_line(rest)
    {quote_prefix, body, _count} = take_blockquote_markers(line, quote_depth, [], 0)

    if String.trim(body) == "" do
      Enum.reverse(acc)
    else
      acc = [{body, byte_size(quote_prefix)} | acc]
      acc = if sep == "", do: acc, else: [{sep, 0} | acc]
      collect_quote_lines(tail, quote_depth, acc)
    end
  end

  defp map_stripped_length(_segments, 0, orig_len), do: orig_len

  defp map_stripped_length([{chunk, prefix_len} | rest], remaining, orig_len) do
    chunk_len = byte_size(chunk)

    if remaining <= chunk_len do
      orig_len + prefix_len + remaining
    else
      map_stripped_length(rest, remaining - chunk_len, orig_len + prefix_len + chunk_len)
    end
  end

  defp find_delimited_html(rest, open_len, closer_regex, quote_depth, indent) do
    after_open = binary_part(rest, open_len, byte_size(rest) - open_len)
    {first_rest, sep, tail} = split_first_line(after_open)

    case Regex.run(closer_regex, first_rest, return: :index) do
      [{start, len} | _] ->
        binary_part(rest, 0, open_len + start + len)

      nil when sep == "" ->
        nil

      nil ->
        offset = open_len + byte_size(first_rest) + byte_size(sep)
        find_delimited_lines(rest, tail, offset, closer_regex, quote_depth, indent, false)
    end
  end

  defp find_delimited_lines(_rest, "", _offset, _closer, _quote_depth, _indent, _prev_blank?), do: nil

  defp find_delimited_lines(rest, remaining, offset, closer_regex, quote_depth, indent, prev_blank?) do
    {line, sep, tail} = split_first_line(remaining)
    {line_prefix, body, line_quotes, line_indent} = parse_line_prefix(line, quote_depth)
    blank? = String.trim(body) == ""

    cond do
      quote_depth > 0 and line_quotes < quote_depth and (prev_blank? or blank?) ->
        nil

      indent >= 4 and prev_blank? and not blank? and line_indent < 2 ->
        nil

      true ->
        case Regex.run(closer_regex, body, return: :index) do
          [{start, len} | _] ->
            binary_part(rest, 0, offset + byte_size(line_prefix) + start + len)

          nil when sep == "" ->
            nil

          nil ->
            next_offset = offset + byte_size(line) + byte_size(sep)
            find_delimited_lines(rest, tail, next_offset, closer_regex, quote_depth, indent, blank?)
        end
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

  defp put_token({:literal, raw} = entry, prefix, quote_depth, acc, tokens) do
    if String.contains?(raw, "\n") do
      @line_break
      |> Regex.split(raw, include_captures: true)
      |> Enum.with_index()
      |> Enum.reduce({acc, tokens}, &shield_literal_part(&1, &2, prefix, quote_depth))
    else
      put_entry(entry, prefix, acc, tokens)
    end
  end

  defp put_token(entry, prefix, _quote_depth, acc, tokens), do: put_entry(entry, prefix, acc, tokens)

  defp shield_literal_part({sep, _}, {acc, tokens}, _prefix, _quote_depth) when sep in ["\n", "\r\n"] do
    {[sep | acc], tokens}
  end

  defp shield_literal_part({line, 0}, {acc, tokens}, prefix, _quote_depth) do
    put_literal_chunk(line, prefix, acc, tokens)
  end

  defp shield_literal_part({line, _}, {acc, tokens}, prefix, quote_depth) do
    {line_prefix, body, _quotes, _indent} = parse_line_prefix(line, quote_depth)
    acc = if line_prefix == "", do: acc, else: [line_prefix | acc]
    put_literal_chunk(body, prefix, acc, tokens)
  end

  defp put_literal_chunk("", _prefix, acc, tokens), do: {acc, tokens}
  defp put_literal_chunk(text, prefix, acc, tokens), do: put_entry({:literal, text}, prefix, acc, tokens)

  defp put_entry(entry, prefix, acc, tokens) do
    key = "#{prefix}#{map_size(tokens)}X"
    {[key | acc], Map.put(tokens, key, entry)}
  end

  defp parse_line_prefix(rest, max_quotes) do
    {quote_prefix, after_quotes, quote_depth} = take_blockquote_markers(rest, max_quotes, [], 0)
    {indent_prefix, after_indent, indent} = take_indent(after_quotes, [], 0)
    {IO.iodata_to_binary([quote_prefix, indent_prefix]), after_indent, quote_depth, indent}
  end

  defp take_blockquote_markers(rest, 0, acc, depth), do: {IO.iodata_to_binary(acc), rest, depth}

  defp take_blockquote_markers(rest, max_quotes, acc, depth) do
    case Regex.run(@quote_marker, rest) do
      [marker] ->
        next_max = if max_quotes == :infinity, do: :infinity, else: max_quotes - 1
        take_blockquote_markers(drop_prefix(rest, marker), next_max, [acc, marker], depth + 1)

      nil ->
        {IO.iodata_to_binary(acc), rest, depth}
    end
  end

  defp take_indent(<<" ", tail::binary>>, acc, cols), do: take_indent(tail, [acc, " "], cols + 1)
  defp take_indent(<<"\t", tail::binary>>, acc, cols), do: take_indent(tail, [acc, "\t"], cols + 4)
  defp take_indent(rest, acc, cols), do: {acc, rest, cols}

  defp split_first_line(binary) do
    case Regex.run(@line_break, binary, return: :index) do
      [{start, len} | _] ->
        {
          binary_part(binary, 0, start),
          binary_part(binary, start, len),
          binary_part(binary, start + len, byte_size(binary) - start - len)
        }

      nil ->
        {binary, "", ""}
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
end
