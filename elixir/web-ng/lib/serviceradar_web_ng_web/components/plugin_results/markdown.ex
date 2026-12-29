defmodule ServiceRadarWebNGWeb.PluginResults.Markdown do
  @moduledoc false

  alias EarmarkParser.AstRenderer
  alias EarmarkParser.Block
  alias EarmarkParser.Context
  alias EarmarkParser.Options
  alias EarmarkParser.Parser
  alias Phoenix.HTML.Safe

  @containers ~w(p h1 h2 h3 h4 h5 h6 blockquote ul em strong del table thead tbody tr th td)
  @code_span ~r/\A(`++)(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])+?(?<!`)\1(?!`)/
  @backtick_run ~r/\A`++/
  @line_break ~r/\r?\n/
  @quote_marker ~r/\A[ ]{0,3}>(?: )?/
  @list_prefix ~r/\A[ ]{0,3}(?:[-*+]|\d{1,9}[.)])[ \t]+/
  @comment_closer ~r/-->/
  @cdata_closer ~r/\]\]>/
  @pi_closer ~r/\?>/
  @raw_open_line ~r"""
  \A<(script|style|textarea)
  (?:(?:\s++|\/(?=[A-Za-z_:]))[A-Za-z_:][A-Za-z0-9_.:-]*+
    (?:\s*+=\s*+(?:"[^"\r\n]*+"|'[^'\r\n]*+'|[^\s"'=<>`]++))?
  )*+\h*+>
  """ix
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
    (?:\s*+=\s*+(?:"[^"]*+"|'[^']*+'|[^\s"'=<>`]++))?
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
  @plain_chunk ~r/\A[^<`\\]++/

  def to_html(content) when is_binary(content) do
    options = Options.normalize(%Options{breaks: true, gfm_tables: true})
    raw_lines = String.split(content, ~r/\r\n?|\n/)
    prefix = unique_token_prefix(content, 0)
    {first_blocks, links, footnotes, first_options} = Parser.parse(raw_lines, options, true)

    state = %{
      code_lines: collect_code_lines(first_blocks, MapSet.new()),
      prefix: prefix,
      tokens: %{},
      missing: MapSet.new()
    }

    {blocks, links, footnotes, final_options, tokens} =
      case shield_delimited_lines(Enum.with_index(raw_lines, 1), state, []) do
        {^raw_lines, tokens} ->
          {first_blocks, links, footnotes, first_options, tokens}

        {shielded_lines, tokens} ->
          {parsed_blocks, parsed_links, parsed_footnotes, parsed_options} = Parser.parse(shielded_lines, options, true)
          {parsed_blocks, parsed_links, parsed_footnotes, parsed_options, tokens}
      end

    {blocks, tokens} = protect_blocks(blocks, prefix, tokens)

    context =
      %Context{options: final_options, links: links}
      |> Context.update_context()
      |> Map.put(:footnotes, footnotes)
      |> Map.put(:options, final_options)

    rendered = AstRenderer.render(blocks, context)
    token_state = %{regex: ~r/#{prefix}\d+X/, entries: tokens}
    {:safe, Enum.map(rendered.value, &render_node(&1, token_state, :prose))}
  end

  defp unique_token_prefix(content, n) do
    prefix = "SRMD#{n}T"
    if String.contains?(content, prefix), do: unique_token_prefix(content, n + 1), else: prefix
  end

  defp collect_code_lines(blocks, acc) do
    Enum.reduce(blocks, acc, fn
      %Block.Code{language: nil, lines: [_ | _] = lines, lnb: lnb}, set ->
        Enum.reduce(lnb..(lnb + length(lines) - 1), set, &MapSet.put(&2, &1))

      %Block.Code{language: lang, lines: lines, lnb: lnb}, set when is_binary(lang) ->
        Enum.reduce(lnb..(lnb + length(lines) + 1), set, &MapSet.put(&2, &1))

      %Block.BlockQuote{blocks: inner}, set ->
        collect_code_lines(inner, set)

      %Block.List{blocks: items}, set ->
        Enum.reduce(items, set, fn %Block.ListItem{blocks: inner}, s -> collect_code_lines(inner, s) end)

      _, set ->
        set
    end)
  end

  defp shield_delimited_lines([], %{tokens: tokens}, acc), do: {Enum.reverse(acc), tokens}

  defp shield_delimited_lines([{line, lnb} | rest], state, acc) do
    if MapSet.member?(state.code_lines, lnb) or not String.contains?(line, "<") do
      shield_delimited_lines(rest, state, [line | acc])
    else
      shield_line_openers(line, rest, state, container_metrics(line), [], acc)
    end
  end

  defp shield_line_openers(rest_line, rest_lines, state, {q, ind} = metrics, line_acc, acc) do
    case scan_delimited_in_line(rest_line, state.prefix, line_acc, state.tokens) do
      {:done, line_chunks, tokens} ->
        out_line = line_chunks |> Enum.reverse() |> IO.iodata_to_binary()
        shield_delimited_lines(rest_lines, %{state | tokens: tokens}, [out_line | acc])

      {:open, line_chunks, open_tail, fallback_raw, closer_regex, tokens} ->
        case find_closing_line(rest_lines, closer_regex, q, state.missing) do
          {:ok, middle, {close_prefix, close_body, close_end}, after_lines} ->
            {line_chunks, tokens} = put_entry({:literal, open_tail}, state.prefix, line_chunks, tokens)
            first_line = line_chunks |> Enum.reverse() |> IO.iodata_to_binary()
            {acc, tokens} = emit_middle_lines(middle, ind, state.prefix, [first_line | acc], tokens)
            {close_head, suffix} = split_at_byte(close_body, close_end)
            {close_chunks, tokens} = shield_prefixed_chunk(close_prefix, close_head, ind, state.prefix, tokens)
            shield_line_openers(suffix, after_lines, %{state | tokens: tokens}, metrics, close_chunks, acc)

          :none ->
            missing = if q == 0, do: MapSet.put(state.missing, closer_regex), else: state.missing
            after_fallback = drop_prefix(open_tail, fallback_raw)
            next_state = %{state | tokens: tokens, missing: missing}
            shield_line_openers(after_fallback, rest_lines, next_state, metrics, [fallback_raw | line_chunks], acc)
        end
    end
  end

  defp scan_delimited_in_line("", _prefix, acc, tokens), do: {:done, acc, tokens}
  defp scan_delimited_in_line(<<"\\\\", t::binary>>, p, acc, tk), do: scan_delimited_in_line(t, p, ["\\\\" | acc], tk)
  defp scan_delimited_in_line(<<"\\`", t::binary>>, p, acc, tk), do: scan_delimited_in_line(t, p, ["\\`" | acc], tk)
  defp scan_delimited_in_line(<<"\\", t::binary>>, p, acc, tk), do: scan_delimited_in_line(t, p, ["\\" | acc], tk)

  defp scan_delimited_in_line(<<"`", _::binary>> = rest, prefix, acc, tokens) do
    chunk = run_match(@code_span, rest) || run_match(@backtick_run, rest)
    scan_delimited_in_line(drop_prefix(rest, chunk), prefix, [chunk | acc], tokens)
  end

  defp scan_delimited_in_line(<<"<", _::binary>> = rest, prefix, acc, tokens) do
    case match_delimited_opener(rest) do
      {:closed, raw} ->
        {acc, tokens} = put_entry({:literal, raw}, prefix, acc, tokens)
        scan_delimited_in_line(drop_prefix(rest, raw), prefix, acc, tokens)

      {:open, fallback_raw, closer_regex} ->
        {:open, acc, rest, fallback_raw, closer_regex, tokens}

      :none ->
        scan_delimited_in_line(drop_prefix(rest, "<"), prefix, ["<" | acc], tokens)
    end
  end

  defp scan_delimited_in_line(rest, prefix, acc, tokens) do
    chunk = run_match(@plain_chunk, rest)
    scan_delimited_in_line(drop_prefix(rest, chunk), prefix, [chunk | acc], tokens)
  end

  defp match_delimited_opener(<<"<!--", _::binary>> = rest) do
    match_same_line_close(rest, 4, @comment_closer, "<!--")
  end

  defp match_delimited_opener(<<"<![CDATA[", _::binary>> = rest) do
    match_same_line_close(rest, 9, @cdata_closer, "<![CDATA[")
  end

  defp match_delimited_opener(<<"<?", _::binary>> = rest) do
    match_same_line_close(rest, 2, @pi_closer, "<?")
  end

  defp match_delimited_opener(rest) do
    case Regex.run(@raw_open_line, rest) do
      [open_tag, tag] ->
        closer = Map.fetch!(@raw_closers, String.downcase(tag))
        match_same_line_close(rest, byte_size(open_tag), closer, open_tag)

      nil ->
        :none
    end
  end

  defp match_same_line_close(rest, open_len, closer_regex, fallback_raw) do
    after_open = binary_part(rest, open_len, byte_size(rest) - open_len)

    case Regex.run(closer_regex, after_open, return: :index) do
      [{start, len} | _] -> {:closed, binary_part(rest, 0, open_len + start + len)}
      nil -> {:open, fallback_raw, closer_regex}
    end
  end

  defp find_closing_line([], _closer_regex, _open_quotes, _missing), do: :none

  defp find_closing_line(lines, closer_regex, open_quotes, missing) do
    if open_quotes == 0 and MapSet.member?(missing, closer_regex) do
      :none
    else
      do_find_closing_line(lines, closer_regex, open_quotes, false, [])
    end
  end

  defp do_find_closing_line([], _closer_regex, _open_quotes, _prev_blank?, _acc), do: :none

  defp do_find_closing_line([{line, _lnb} | rest], closer_regex, open_quotes, prev_blank?, acc) do
    {quote_prefix, body, q_count} = take_quote_markers(line, open_quotes, [], 0)
    blank? = String.trim(body) == ""

    if open_quotes > 0 and q_count < open_quotes and (prev_blank? or blank?) do
      :none
    else
      case Regex.run(closer_regex, body, return: :index) do
        [{start, len} | _] -> {:ok, Enum.reverse(acc), {quote_prefix, body, start + len}, rest}
        nil -> do_find_closing_line(rest, closer_regex, open_quotes, blank?, [{quote_prefix, body} | acc])
      end
    end
  end

  defp emit_middle_lines(middle, open_indent, prefix, acc, tokens) do
    Enum.reduce(middle, {acc, tokens}, fn
      {quote_prefix, ""}, {acc, tokens} ->
        {[quote_prefix | acc], tokens}

      {quote_prefix, body}, {acc, tokens} ->
        {chunks, tokens} = shield_prefixed_chunk(quote_prefix, body, open_indent, prefix, tokens)
        {[chunks |> Enum.reverse() |> IO.iodata_to_binary() | acc], tokens}
    end)
  end

  defp shield_prefixed_chunk(quote_prefix, body, open_indent, prefix, tokens) do
    {indent_prefix, content} = do_split_indent(body, open_indent, [])
    full_prefix = IO.iodata_to_binary([quote_prefix, indent_prefix])
    base = if full_prefix == "", do: [], else: [full_prefix]
    if content == "", do: {base, tokens}, else: put_entry({:literal, content}, prefix, base, tokens)
  end

  defp container_metrics(line) do
    {_quote_prefix, after_quotes, quotes} = take_quote_markers(line, :infinity, [], 0)
    {quotes, byte_size(run_match(@list_prefix, after_quotes) || "")}
  end

  defp take_quote_markers(rest, 0, acc, depth), do: {IO.iodata_to_binary(acc), rest, depth}

  defp take_quote_markers(rest, max_quotes, acc, depth) do
    case Regex.run(@quote_marker, rest) do
      [marker] ->
        next_max = if max_quotes == :infinity, do: :infinity, else: max_quotes - 1
        take_quote_markers(drop_prefix(rest, marker), next_max, [acc, marker], depth + 1)

      nil ->
        {IO.iodata_to_binary(acc), rest, depth}
    end
  end

  defp do_split_indent(<<" ", tail::binary>>, rem, acc) when rem > 0, do: do_split_indent(tail, rem - 1, [acc, " "])
  defp do_split_indent(<<"\t", tail::binary>>, rem, acc) when rem >= 4, do: do_split_indent(tail, rem - 4, [acc, "\t"])
  defp do_split_indent(rest, _rem, acc), do: {acc, rest}

  defp protect_blocks(blocks, prefix, tokens) do
    Enum.map_reduce(blocks, tokens, &protect_block(&1, prefix, &2))
  end

  defp protect_block(%Block.Code{} = block, _prefix, tokens), do: {block, tokens}

  defp protect_block(%Block.BlockQuote{blocks: inner} = block, prefix, tokens) do
    {inner, tokens} = protect_blocks(inner, prefix, tokens)
    {%{block | blocks: inner}, tokens}
  end

  defp protect_block(%Block.List{blocks: items} = block, prefix, tokens) do
    {items, tokens} =
      Enum.map_reduce(items, tokens, fn %Block.ListItem{blocks: inner} = item, acc ->
        {inner, acc} = protect_blocks(inner, prefix, acc)
        {%{item | blocks: inner}, acc}
      end)

    {%{block | blocks: items}, tokens}
  end

  defp protect_block(%Block.Heading{content: content} = block, prefix, tokens) do
    {content, tokens} = protect_inline(content, prefix, tokens)
    {%{block | content: content}, tokens}
  end

  defp protect_block(%Block.Table{header: header, rows: rows} = block, prefix, tokens) do
    {header, tokens} = protect_table_row(header, prefix, tokens)
    {rows, tokens} = Enum.map_reduce(rows, tokens, &protect_table_row(&1, prefix, &2))
    {%{block | header: header, rows: rows}, tokens}
  end

  defp protect_block(%Block.Para{lines: lines} = block, prefix, tokens) do
    {protected, tokens} = protect_inline(join_lines(lines), prefix, tokens)
    {%{block | lines: [protected]}, tokens}
  end

  defp protect_block(%Block.Text{line: line} = block, prefix, tokens) do
    {protected, tokens} = protect_inline(join_lines(line), prefix, tokens)
    {%{block | line: protected}, tokens}
  end

  defp protect_block(block, _prefix, tokens), do: {block, tokens}

  defp protect_table_row(nil, _prefix, tokens), do: {nil, tokens}
  defp protect_table_row(cells, prefix, tokens), do: Enum.map_reduce(cells, tokens, &protect_inline(&1, prefix, &2))

  defp protect_inline(text, prefix, tokens) do
    {chunks, tokens} = scan_inline(text, prefix, [], tokens)
    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), tokens}
  end

  defp scan_inline("", _prefix, acc, tokens), do: {acc, tokens}
  defp scan_inline(<<"\\\\", tail::binary>>, p, acc, t), do: scan_inline(tail, p, ["\\\\" | acc], t)
  defp scan_inline(<<"\\`", tail::binary>>, p, acc, t), do: scan_inline(tail, p, ["\\`" | acc], t)
  defp scan_inline(<<"\\", tail::binary>>, p, acc, t), do: scan_inline(tail, p, ["\\" | acc], t)

  defp scan_inline(<<"`", _::binary>> = rest, prefix, acc, tokens) do
    chunk = run_match(@code_span, rest) || run_match(@backtick_run, rest)
    scan_inline(drop_prefix(rest, chunk), prefix, [chunk | acc], tokens)
  end

  defp scan_inline(<<"<", _::binary>> = rest, prefix, acc, tokens) do
    {raw, entry} = match_angle_token(rest)
    {acc, tokens} = put_token(entry, prefix, acc, tokens)
    scan_inline(drop_prefix(rest, raw), prefix, acc, tokens)
  end

  defp scan_inline(rest, prefix, acc, tokens) do
    chunk = run_match(@plain_chunk, rest)
    scan_inline(drop_prefix(rest, chunk), prefix, [chunk | acc], tokens)
  end

  defp match_angle_token(rest) do
    case Regex.run(@uri_autolink, rest) do
      [raw, url] -> {raw, {:autolink, raw, url, url}}
      nil -> match_html_or_email(rest)
    end
  end

  defp match_html_or_email(rest) do
    case run_match(@html_decl, rest) || run_match(@html_close_tag, rest) do
      raw when is_binary(raw) -> {raw, {:literal, raw}}
      nil -> match_open_tag_or_email(rest)
    end
  end

  defp match_open_tag_or_email(rest) do
    case run_match(@html_open_tag, rest) do
      open_tag when is_binary(open_tag) ->
        raw = expand_inline_raw_element(rest, open_tag)
        {raw, {:literal, raw}}

      nil ->
        case Regex.run(@email_autolink, rest) do
          [raw, email] -> {raw, {:autolink, raw, "mailto:" <> email, email}}
          nil -> {"<", {:literal, "<"}}
        end
    end
  end

  defp expand_inline_raw_element(rest, open_tag) do
    case Regex.run(@raw_element_name, open_tag) do
      [_, tag] ->
        closer = Map.fetch!(@raw_closers, String.downcase(tag))
        open_len = byte_size(open_tag)
        after_open = binary_part(rest, open_len, byte_size(rest) - open_len)

        case Regex.run(closer, after_open, return: :index) do
          [{start, len} | _] -> binary_part(rest, 0, open_len + start + len)
          nil -> open_tag
        end

      nil ->
        open_tag
    end
  end

  defp put_token({:literal, raw}, prefix, acc, tokens), do: shield_text(raw, prefix, acc, tokens)
  defp put_token(entry, prefix, acc, tokens), do: put_entry(entry, prefix, acc, tokens)

  defp shield_text(raw, prefix, acc, tokens) do
    if String.contains?(raw, "\n") do
      @line_break
      |> Regex.split(raw, include_captures: true)
      |> Enum.reduce({acc, tokens}, fn
        sep, {acc, tokens} when sep in ["\n", "\r\n"] -> {[sep | acc], tokens}
        "", {acc, tokens} -> {acc, tokens}
        line, {acc, tokens} -> put_entry({:literal, line}, prefix, acc, tokens)
      end)
    else
      put_entry({:literal, raw}, prefix, acc, tokens)
    end
  end

  defp put_entry(entry, prefix, acc, tokens) do
    key = "#{prefix}#{map_size(tokens)}X"
    {[key | acc], Map.put(tokens, key, entry)}
  end

  defp join_lines(lines) when is_list(lines), do: Enum.join(lines, "\n")
  defp join_lines(line) when is_binary(line), do: line

  defp split_at_byte(binary, pos), do: {binary_part(binary, 0, pos), binary_part(binary, pos, byte_size(binary) - pos)}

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
