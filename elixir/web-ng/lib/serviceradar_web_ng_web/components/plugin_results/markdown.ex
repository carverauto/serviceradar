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
    lines = String.split(content, ~r/\r\n?|\n/)
    {blocks, links, footnotes, options} = Parser.parse(lines, options, true)
    prefix = unique_token_prefix(content, 0)
    {blocks, tokens} = protect_blocks(blocks, prefix, %{}, MapSet.new())

    context =
      %Context{options: options, links: links}
      |> Context.update_context()
      |> Map.put(:footnotes, footnotes)
      |> Map.put(:options, options)

    rendered = AstRenderer.render(blocks, context)
    token_state = %{regex: ~r/#{prefix}\d+X/, entries: tokens}
    {:safe, Enum.map(rendered.value, &render_node(&1, token_state, :prose))}
  end

  defp unique_token_prefix(content, n) do
    prefix = "SRMD#{n}T"
    if String.contains?(content, prefix), do: unique_token_prefix(content, n + 1), else: prefix
  end

  defp protect_blocks([], _prefix, tokens, _missing), do: {[], tokens}

  defp protect_blocks([%Block.Code{} = block | rest], prefix, tokens, missing) do
    {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
    {[block | rest_blocks], tokens}
  end

  defp protect_blocks([%Block.BlockQuote{blocks: inner} = block | rest], prefix, tokens, missing) do
    {inner, tokens} = protect_blocks(inner, prefix, tokens, MapSet.new())
    {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
    {[%{block | blocks: inner} | rest_blocks], tokens}
  end

  defp protect_blocks([%Block.List{blocks: items} = block | rest], prefix, tokens, missing) do
    {items, tokens} =
      Enum.map_reduce(items, tokens, fn %Block.ListItem{blocks: inner} = item, acc_tokens ->
        {inner, acc_tokens} = protect_blocks(inner, prefix, acc_tokens, MapSet.new())
        {%{item | blocks: inner}, acc_tokens}
      end)

    {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
    {[%{block | blocks: items} | rest_blocks], tokens}
  end

  defp protect_blocks([%Block.Heading{content: content} = block | rest], prefix, tokens, missing) do
    {content, tokens} = protect_inline(content, prefix, tokens)
    {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
    {[%{block | content: content} | rest_blocks], tokens}
  end

  defp protect_blocks([%Block.Table{header: header, rows: rows} = block | rest], prefix, tokens, missing) do
    {header, tokens} = protect_table_row(header, prefix, tokens)
    {rows, tokens} = Enum.map_reduce(rows, tokens, &protect_table_row(&1, prefix, &2))
    {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
    {[%{block | header: header, rows: rows} | rest_blocks], tokens}
  end

  defp protect_blocks([%Block.Para{} = block | rest], prefix, tokens, missing) do
    protect_prose_block(block, rest, prefix, tokens, missing)
  end

  defp protect_blocks([%Block.Text{} = block | rest], prefix, tokens, missing) do
    protect_prose_block(block, rest, prefix, tokens, missing)
  end

  defp protect_blocks([block | rest], prefix, tokens, missing) do
    {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
    {[block | rest_blocks], tokens}
  end

  defp protect_table_row(nil, _prefix, tokens), do: {nil, tokens}

  defp protect_table_row(cells, prefix, tokens) when is_list(cells) do
    Enum.map_reduce(cells, tokens, &protect_inline(&1, prefix, &2))
  end

  defp protect_prose_block(block, rest, prefix, tokens, missing) do
    text = prose_text(block)

    case scan_inline(text, prefix, [], tokens, rest, missing) do
      {:done, chunks, tokens, missing} ->
        protected = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        {rest_blocks, tokens} = protect_blocks(rest, prefix, tokens, missing)
        {[put_prose_text(block, protected) | rest_blocks], tokens}

      {:cross_block, acc, tail, tokens, middle, closer_block, after_blocks, closer_regex, missing} ->
        {acc, tokens} = shield_text(tail, prefix, acc, tokens)
        first_block = put_prose_text(block, acc |> Enum.reverse() |> IO.iodata_to_binary())
        {literal_middle, tokens} = Enum.flat_map_reduce(middle, tokens, &literalize_block(&1, prefix, &2))
        {closer_blocks, tokens} = finish_closer_block(closer_block, closer_regex, after_blocks, prefix, tokens, missing)
        {[first_block | literal_middle ++ closer_blocks], tokens}
    end
  end

  defp finish_closer_block(closer_block, closer_regex, after_blocks, prefix, tokens, missing) do
    text = prose_text(closer_block)
    [{start, len} | _] = Regex.run(closer_regex, text, return: :index)
    split_at = start + len
    head = binary_part(text, 0, split_at)
    tail = binary_part(text, split_at, byte_size(text) - split_at)
    {head_chunks, tokens} = shield_text(head, prefix, [], tokens)
    head_protected = head_chunks |> Enum.reverse() |> IO.iodata_to_binary()

    if tail == "" do
      {rest_blocks, tokens} = protect_blocks(after_blocks, prefix, tokens, missing)
      {[put_prose_text(closer_block, head_protected) | rest_blocks], tokens}
    else
      tail_block = put_prose_text(closer_block, tail)
      {[first_tail | rest_tail], tokens} = protect_prose_block(tail_block, after_blocks, prefix, tokens, missing)
      merged = put_prose_text(closer_block, head_protected <> prose_text(first_tail))
      {[merged | rest_tail], tokens}
    end
  end

  defp protect_inline(text, prefix, tokens) do
    {:done, chunks, tokens, _missing} = scan_inline(text, prefix, [], tokens, [], MapSet.new())
    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), tokens}
  end

  defp scan_inline("", _prefix, acc, tokens, _rest_blocks, missing), do: {:done, acc, tokens, missing}

  defp scan_inline(<<"\\\\", tail::binary>>, prefix, acc, tokens, rest_blocks, missing) do
    scan_inline(tail, prefix, ["\\\\" | acc], tokens, rest_blocks, missing)
  end

  defp scan_inline(<<"\\`", tail::binary>>, prefix, acc, tokens, rest_blocks, missing) do
    scan_inline(tail, prefix, ["\\`" | acc], tokens, rest_blocks, missing)
  end

  defp scan_inline(<<"\\", tail::binary>>, prefix, acc, tokens, rest_blocks, missing) do
    scan_inline(tail, prefix, ["\\" | acc], tokens, rest_blocks, missing)
  end

  defp scan_inline(<<"`", _::binary>> = rest, prefix, acc, tokens, rest_blocks, missing) do
    chunk = run_match(@code_span, rest) || run_match(@backtick_run, rest)
    scan_inline(drop_prefix(rest, chunk), prefix, [chunk | acc], tokens, rest_blocks, missing)
  end

  defp scan_inline(<<"<", _::binary>> = rest, prefix, acc, tokens, rest_blocks, missing) do
    case match_angle_token(rest) do
      {:token, raw, entry} ->
        {acc, tokens} = put_token(entry, prefix, acc, tokens)
        scan_inline(drop_prefix(rest, raw), prefix, acc, tokens, rest_blocks, missing)

      {:unclosed, fallback_raw, closer_regex} ->
        case find_closing_sibling(rest_blocks, closer_regex, missing) do
          {:ok, middle, closer_block, after_blocks} ->
            {:cross_block, acc, rest, tokens, middle, closer_block, after_blocks, closer_regex, missing}

          :none ->
            missing = MapSet.put(missing, closer_regex)
            {acc, tokens} = put_token({:literal, fallback_raw}, prefix, acc, tokens)
            scan_inline(drop_prefix(rest, fallback_raw), prefix, acc, tokens, rest_blocks, missing)
        end
    end
  end

  defp scan_inline(rest, prefix, acc, tokens, rest_blocks, missing) do
    chunk = run_match(@plain_chunk, rest)
    scan_inline(drop_prefix(rest, chunk), prefix, [chunk | acc], tokens, rest_blocks, missing)
  end

  defp match_angle_token(rest) do
    case Regex.run(@uri_autolink, rest) do
      [raw, url] -> {:token, raw, {:autolink, raw, url, url}}
      nil -> match_html_or_email(rest)
    end
  end

  defp match_html_or_email(<<"<!--", _::binary>> = rest) do
    match_delimited_in_text(rest, 4, @comment_closer, "<")
  end

  defp match_html_or_email(<<"<![CDATA[", _::binary>> = rest) do
    match_delimited_in_text(rest, 9, @cdata_closer, "<")
  end

  defp match_html_or_email(<<"<?", _::binary>> = rest) do
    match_delimited_in_text(rest, 2, @pi_closer, "<")
  end

  defp match_html_or_email(rest) do
    case run_match(@html_decl, rest) || run_match(@html_close_tag, rest) do
      raw when is_binary(raw) -> {:token, raw, {:literal, raw}}
      nil -> match_open_tag_or_email(rest)
    end
  end

  defp match_open_tag_or_email(rest) do
    case run_match(@html_open_tag, rest) do
      open_tag when is_binary(open_tag) ->
        case Regex.run(@raw_element_name, open_tag) do
          [_, tag] ->
            closer = Map.fetch!(@raw_closers, String.downcase(tag))
            match_delimited_in_text(rest, byte_size(open_tag), closer, open_tag)

          nil ->
            {:token, open_tag, {:literal, open_tag}}
        end

      nil ->
        case Regex.run(@email_autolink, rest) do
          [raw, email] -> {:token, raw, {:autolink, raw, "mailto:" <> email, email}}
          nil -> {:token, "<", {:literal, "<"}}
        end
    end
  end

  defp match_delimited_in_text(rest, open_len, closer_regex, fallback_raw) do
    after_open = binary_part(rest, open_len, byte_size(rest) - open_len)

    case Regex.run(closer_regex, after_open, return: :index) do
      [{start, len} | _] ->
        raw = binary_part(rest, 0, open_len + start + len)
        {:token, raw, {:literal, raw}}

      nil ->
        {:unclosed, fallback_raw, closer_regex}
    end
  end

  defp find_closing_sibling([], _closer_regex, _missing), do: :none

  defp find_closing_sibling(blocks, closer_regex, missing) do
    if MapSet.member?(missing, closer_regex) do
      :none
    else
      do_find_closing_sibling(blocks, closer_regex, [])
    end
  end

  defp do_find_closing_sibling([], _closer_regex, _acc), do: :none

  defp do_find_closing_sibling([%Block.Para{} = block | rest], closer_regex, acc) do
    if Regex.match?(closer_regex, prose_text(block)) do
      {:ok, Enum.reverse(acc), block, rest}
    else
      do_find_closing_sibling(rest, closer_regex, [block | acc])
    end
  end

  defp do_find_closing_sibling([%Block.Text{} = block | rest], closer_regex, acc) do
    if Regex.match?(closer_regex, prose_text(block)) do
      {:ok, Enum.reverse(acc), block, rest}
    else
      do_find_closing_sibling(rest, closer_regex, [block | acc])
    end
  end

  defp do_find_closing_sibling([block | rest], closer_regex, acc) do
    do_find_closing_sibling(rest, closer_regex, [block | acc])
  end

  defp literalize_block(%Block.Para{lines: lines, lnb: lnb}, prefix, tokens) do
    literal_para(join_lines(lines), lnb, prefix, tokens)
  end

  defp literalize_block(%Block.Text{line: line, lnb: lnb}, prefix, tokens) do
    literal_para(join_lines(line), lnb, prefix, tokens)
  end

  defp literalize_block(%Block.Code{lines: lines, lnb: lnb}, prefix, tokens) do
    literal_para(join_lines(lines), lnb, prefix, tokens)
  end

  defp literalize_block(%Block.Heading{level: level, content: content, lnb: lnb}, prefix, tokens) do
    literal_para("#{String.duplicate("#", level)} #{content}", lnb, prefix, tokens)
  end

  defp literalize_block(%Block.BlockQuote{blocks: inner}, prefix, tokens) do
    Enum.flat_map_reduce(inner, tokens, &literalize_block(&1, prefix, &2))
  end

  defp literalize_block(%Block.List{blocks: items}, prefix, tokens) do
    Enum.flat_map_reduce(items, tokens, fn %Block.ListItem{blocks: inner}, acc_tokens ->
      Enum.flat_map_reduce(inner, acc_tokens, &literalize_block(&1, prefix, &2))
    end)
  end

  defp literalize_block(%Block.Ruler{type: type, lnb: lnb}, prefix, tokens) do
    literal_para(String.duplicate(type, 3), lnb, prefix, tokens)
  end

  defp literalize_block(%Block.Table{header: header, rows: rows, lnb: lnb}, prefix, tokens) do
    all_rows = if is_list(header), do: [header | rows], else: rows
    literal_para(Enum.map_join(all_rows, "\n", &Enum.join(&1, " | ")), lnb, prefix, tokens)
  end

  defp literalize_block(_block, _prefix, tokens), do: {[], tokens}

  defp literal_para(text, lnb, prefix, tokens) do
    {chunks, tokens} = shield_text(text, prefix, [], tokens)
    {[%Block.Para{lnb: lnb, lines: [chunks |> Enum.reverse() |> IO.iodata_to_binary()]}], tokens}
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

  defp prose_text(%Block.Para{lines: lines}), do: join_lines(lines)
  defp prose_text(%Block.Text{line: line}), do: join_lines(line)

  defp put_prose_text(%Block.Para{} = block, text), do: %{block | lines: [text]}
  defp put_prose_text(%Block.Text{} = block, text), do: %{block | line: text}

  defp join_lines(lines) when is_list(lines), do: Enum.join(lines, "\n")
  defp join_lines(line) when is_binary(line), do: line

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
