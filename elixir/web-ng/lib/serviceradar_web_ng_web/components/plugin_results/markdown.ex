defmodule ServiceRadarWebNGWeb.PluginResults.Markdown do
  @moduledoc false

  alias EarmarkParser.Block
  alias EarmarkParser.Options
  alias EarmarkParser.Parser
  alias Phoenix.HTML.Safe

  @containers ~w(p h1 h2 h3 h4 h5 h6 blockquote ul em strong del table thead tbody tr th td)
  @code_span ~r/\A(`++)(?:(?!\r?\n[ \t]*+\r?\n)[\s\S])+?(?<!`)\1(?!`)/
  @backtick_run ~r/\A`++/
  @line_break ~r/\r?\n/
  @quote_marker ~r/\A[ ]{0,3}>(?: )?/
  @list_prefix ~r/\A[ ]{0,3}(?:[-*+]|\d{1,9}[.)])[ \t]+/
  @leading_ws ~r/\A[ \t]++/
  @tag_start ~r/\A<[A-Za-z][A-Za-z0-9-]*+(?:\s|\/[A-Za-z_:]|\/?>)/
  @tag_name ~r/\A<[A-Za-z][A-Za-z0-9-]*+/
  @tag_attrs ~r"""
  \A(?:(?:[ \t]++|\/(?=[A-Za-z_:]))[A-Za-z_:][A-Za-z0-9_.:-]*+
    (?:[ \t]*+=[ \t]*+(?:"[^"]*+"|'[^']*+'|[^\s"'=<>`]++)|(?!\s*+=)))*+
  """x
  @tag_open_val ~r/\A(?:[ \t]++|\/(?=[A-Za-z_:]))[A-Za-z_:][A-Za-z0-9_.:-]*+[ \t]*+=[ \t]*+(["'])?/
  @tag_end ~r/\A[ \t]*+\/?>/
  @tag_eq ~r/\A[ \t]*+=/
  @tag_unquoted ~r/\A[^\s"'=<>`]++/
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
  @safe_url_prefixes ["#", "/", "http://", "https://", "mailto:", "tel:"]

  def to_html(content) when is_binary(content) do
    options = Options.normalize(%Options{breaks: true, gfm_tables: true})
    {first_blocks, _, _, _} = content |> String.split(~r/\r\n?|\n/) |> Parser.parse(options, true)
    code_lines = collect_code_lines(first_blocks, MapSet.new())
    {source, tokens} = protect_source(content, code_lines)

    case EarmarkParser.as_ast(source, breaks: true, gfm_tables: true) do
      {:ok, nodes, _} -> {:safe, Enum.map(nodes, &render_node(&1, tokens, :prose))}
      {:error, _, _} -> Phoenix.HTML.html_escape(content)
    end
  end

  defp protect_source(content, code_lines) do
    prefix = unique_token_prefix(content, 0)
    state = %{code_lines: code_lines, prefix: prefix, tokens: %{}, missing: MapSet.new()}
    {chunks, state} = scan_source(content, 1, true, {0, []}, state, [])
    {chunks |> Enum.reverse() |> IO.iodata_to_binary(), %{regex: ~r/#{prefix}\d+X/, entries: state.tokens}}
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

  defp scan_source("", _lnb, _line_start?, _ctx, state, acc), do: {acc, state}

  defp scan_source(rest, lnb, true, _ctx, state, acc) do
    if MapSet.member?(state.code_lines, lnb) do
      {line, sep, tail} = split_first_line(rest)
      scan_source(tail, if(sep == "", do: lnb, else: lnb + 1), true, {0, []}, state, [sep, line | acc])
    else
      {prefix_str, body, ctx} = parse_container_prefix(rest)
      scan_source(body, lnb, false, ctx, state, if(prefix_str == "", do: acc, else: [prefix_str | acc]))
    end
  end

  defp scan_source(<<"\\\\", t::binary>>, l, false, c, s, a), do: scan_source(t, l, false, c, s, ["\\\\" | a])
  defp scan_source(<<"\\`", t::binary>>, l, false, c, s, a), do: scan_source(t, l, false, c, s, ["\\`" | a])
  defp scan_source(<<"\\", t::binary>>, l, false, c, s, a), do: scan_source(t, l, false, c, s, ["\\" | a])
  defp scan_source(<<"\n", t::binary>>, l, false, _c, s, a), do: scan_source(t, l + 1, true, {0, []}, s, ["\n" | a])

  defp scan_source(<<"`", _::binary>> = rest, lnb, false, ctx, state, acc) do
    chunk = run_match(@code_span, rest) || run_match(@backtick_run, rest)
    {shielded, state} = shield_code_span(chunk, state)
    next_lnb = lnb + count_newlines(chunk)
    scan_source(drop_prefix(rest, chunk), next_lnb, String.ends_with?(chunk, "\n"), ctx, state, [shielded | acc])
  end

  defp scan_source(<<"<", _::binary>> = rest, lnb, false, ctx, state, acc) do
    {raw, entry, state} = match_angle_token(rest, ctx, state)
    {acc, state} = put_token(entry, ctx, state, acc)
    next_lnb = lnb + count_newlines(raw)
    scan_source(drop_prefix(rest, raw), next_lnb, String.ends_with?(raw, "\n"), ctx, state, acc)
  end

  defp scan_source(rest, lnb, false, ctx, state, acc) do
    chunk = run_match(@plain_chunk, rest)
    scan_source(drop_prefix(rest, chunk), lnb, false, ctx, state, [chunk | acc])
  end

  defp shield_code_span(chunk, state) do
    if String.contains?(chunk, "\n") and String.contains?(chunk, "<") do
      {[key], state} = put_entry({:literal, "<"}, state, [])
      {String.replace(chunk, "<", key), state}
    else
      {chunk, state}
    end
  end

  defp match_angle_token(rest, ctx, state) do
    case Regex.run(@uri_autolink, rest) do
      [raw, url] -> {raw, {:autolink, raw, url, url}, state}
      nil -> match_html_or_email(rest, ctx, state)
    end
  end

  defp match_html_or_email(<<"<!--", _::binary>> = r, c, s), do: match_delimited(r, 4, @comment_closer, "<", c, s)
  defp match_html_or_email(<<"<![CDATA[", _::binary>> = r, c, s), do: match_delimited(r, 9, @cdata_closer, "<", c, s)
  defp match_html_or_email(<<"<?", _::binary>> = r, c, s), do: match_delimited(r, 2, @pi_closer, "<", c, s)

  defp match_html_or_email(rest, ctx, state) do
    case run_match(@html_decl, rest) || run_match(@html_close_tag, rest) do
      raw when is_binary(raw) -> {raw, {:literal, raw}, state}
      nil -> match_open_tag_or_email(rest, ctx, state)
    end
  end

  defp match_open_tag_or_email(rest, ctx, state) do
    case match_open_tag(rest, ctx) do
      open_tag when is_binary(open_tag) ->
        maybe_match_raw_element(rest, open_tag, ctx, state)

      nil ->
        case Regex.run(@email_autolink, rest) do
          [raw, email] -> {raw, {:autolink, raw, "mailto:" <> email, email}, state}
          nil -> {"<", {:literal, "<"}, state}
        end
    end
  end

  defp maybe_match_raw_element(rest, open_tag, ctx, state) do
    with false <- String.ends_with?(open_tag, "/>"),
         [_, tag] <- Regex.run(@raw_element_name, open_tag) do
      closer = Map.fetch!(@raw_closers, String.downcase(tag))
      match_delimited(rest, byte_size(open_tag), closer, open_tag, ctx, state)
    else
      _ -> {open_tag, {:literal, open_tag}, state}
    end
  end

  defp match_delimited(rest, open_len, closer_regex, fallback, {quotes, _} = ctx, state) do
    case find_delimited(rest, open_len, closer_regex, ctx, state) do
      {:ok, raw} ->
        {raw, {:literal, raw}, state}

      :none ->
        missing = if quotes == 0, do: MapSet.put(state.missing, closer_regex), else: state.missing
        {fallback, {:literal, fallback}, %{state | missing: missing}}
    end
  end

  defp match_open_tag(rest, {quotes, _} = ctx) do
    if Regex.match?(@tag_start, rest) do
      {first_line, sep, _tail} = split_first_line(rest)

      case run_match(@html_open_tag, first_line) do
        match when is_binary(match) -> match
        nil when sep == "" -> nil
        nil when quotes == 0 -> run_match(@html_open_tag, rest)
        nil -> match_quoted_open_tag(rest, ctx)
      end
    end
  end

  defp match_quoted_open_tag(rest, ctx) do
    {first_line, sep, tail} = split_first_line(rest)
    tag_name = run_match(@tag_name, first_line)

    with state when state != :invalid <- advance_tag_line(drop_prefix(first_line, tag_name), :need_sep),
         {:ok, segments} <- collect_quote_tag_lines(tail, ctx, state, [{sep, 0}, {first_line, 0}]),
         stripped = segments |> Enum.map(&elem(&1, 0)) |> IO.iodata_to_binary(),
         match when is_binary(match) <- run_match(@html_open_tag, stripped) do
      binary_part(rest, 0, map_stripped_length(segments, byte_size(match), 0))
    else
      _ -> nil
    end
  end

  defp collect_quote_tag_lines("", _ctx, _state, _acc), do: :none

  defp collect_quote_tag_lines(rest, ctx, state, acc) do
    {line, sep, tail} = split_first_line(rest)
    {prefix, body, _q} = strip_continuation_prefix(line, ctx)

    if String.trim(body) == "" do
      :none
    else
      acc = [{body, byte_size(prefix)} | acc]

      case advance_tag_line(body, state) do
        :done -> {:ok, Enum.reverse(acc)}
        :invalid -> :none
        _ when sep == "" -> :none
        next_state -> collect_quote_tag_lines(tail, ctx, next_state, [{sep, 0} | acc])
      end
    end
  end

  defp advance_tag_line(bin, {:quote, delim}) do
    case :binary.match(bin, delim) do
      {pos, 1} -> advance_tag_line(drop_prefix(bin, pos + 1), :need_sep)
      :nomatch -> {:quote, delim}
    end
  end

  defp advance_tag_line(bin, :after_ws), do: advance_tag_line(" " <> bin, :need_sep)

  defp advance_tag_line(bin, :after_name) do
    case run_match(@tag_eq, bin) do
      eq when is_binary(eq) -> advance_tag_line(drop_prefix(bin, eq), :before_val)
      nil -> advance_tag_line(" " <> bin, :need_sep)
    end
  end

  defp advance_tag_line(bin, :before_val) do
    case drop_prefix(bin, run_match(@leading_ws, bin) || "") do
      "" -> :before_val
      <<"\"", tail::binary>> -> advance_tag_line(tail, {:quote, "\""})
      <<"'", tail::binary>> -> advance_tag_line(tail, {:quote, "'"})
      trimmed -> advance_unquoted(trimmed)
    end
  end

  defp advance_tag_line(bin, :need_sep) do
    attrs = run_match(@tag_attrs, bin)
    rem = drop_prefix(bin, attrs)

    cond do
      Regex.match?(@tag_end, rem) ->
        :done

      String.trim(rem) == "" ->
        if attrs == "" or String.ends_with?(attrs, ["\"", "'"]), do: :after_ws, else: :after_name

      true ->
        advance_open_val(Regex.run(@tag_open_val, rem), rem)
    end
  end

  defp advance_unquoted(trimmed) do
    case run_match(@tag_unquoted, trimmed) do
      val when is_binary(val) -> advance_tag_line(drop_prefix(trimmed, val), :need_sep)
      nil -> :invalid
    end
  end

  defp advance_open_val([_, delim], _rem), do: {:quote, delim}
  defp advance_open_val([full], rem) when byte_size(full) == byte_size(rem), do: :before_val
  defp advance_open_val(_, _rem), do: :invalid

  defp map_stripped_length(_segments, 0, orig_len), do: orig_len

  defp map_stripped_length([{chunk, prefix_len} | rest], remaining, orig_len) do
    chunk_len = byte_size(chunk)

    if remaining <= chunk_len do
      orig_len + prefix_len + remaining
    else
      map_stripped_length(rest, remaining - chunk_len, orig_len + prefix_len + chunk_len)
    end
  end

  defp find_delimited(rest, open_len, closer_regex, {quotes, _} = ctx, state) do
    after_open = binary_part(rest, open_len, byte_size(rest) - open_len)
    {first_rest, sep, tail} = split_first_line(after_open)

    case Regex.run(closer_regex, first_rest, return: :index) do
      [{start, len} | _] ->
        {:ok, binary_part(rest, 0, open_len + start + len)}

      nil when sep == "" ->
        :none

      nil ->
        if quotes == 0 and MapSet.member?(state.missing, closer_regex) do
          :none
        else
          offset = open_len + byte_size(first_rest) + byte_size(sep)
          find_delimited_lines(rest, tail, offset, closer_regex, ctx, false)
        end
    end
  end

  defp find_delimited_lines(_rest, "", _offset, _closer, _ctx, _prev_blank?), do: :none

  defp find_delimited_lines(rest, remaining, offset, closer_regex, {quotes, _} = ctx, prev_blank?) do
    {line, sep, tail} = split_first_line(remaining)
    {line_prefix, body, q_count} = strip_continuation_prefix(line, ctx)
    blank? = String.trim(body) == ""

    if quotes > 0 and q_count < quotes and (prev_blank? or blank?) do
      :none
    else
      case Regex.run(closer_regex, body, return: :index) do
        [{start, len} | _] ->
          {:ok, binary_part(rest, 0, offset + byte_size(line_prefix) + start + len)}

        nil when sep == "" ->
          :none

        nil ->
          next_offset = offset + byte_size(line) + byte_size(sep)
          find_delimited_lines(rest, tail, next_offset, closer_regex, ctx, blank?)
      end
    end
  end

  defp put_token({:literal, raw} = entry, ctx, state, acc) do
    if String.contains?(raw, "\n") do
      {acc, state, _} =
        @line_break
        |> Regex.split(raw, include_captures: true)
        |> Enum.with_index()
        |> Enum.reduce({acc, state, false}, &shield_literal_part(&1, &2, ctx))

      {acc, state}
    else
      put_entry(entry, state, acc)
    end
  end

  defp put_token(entry, _ctx, state, acc), do: put_entry(entry, state, acc)

  defp shield_literal_part({sep, _}, {acc, s, b?}, _ctx) when sep in ["\n", "\r\n"], do: {[sep | acc], s, b?}

  defp shield_literal_part({line, 0}, {acc, state, _b?}, _ctx) do
    {acc, state} = put_nonempty_literal(line, state, acc)
    {acc, state, false}
  end

  defp shield_literal_part({line, _}, {acc, state, prev_blank?}, ctx) do
    {container_prefix, body, _q} = strip_continuation_prefix(line, ctx)

    cond do
      String.trim(body) == "" ->
        {prepend_nonempty(acc, container_prefix), state, true}

      prev_blank? ->
        {acc, state} = put_nonempty_literal(body, state, prepend_nonempty(acc, container_prefix))
        {acc, state, false}

      true ->
        ws = run_match(@leading_ws, body) || ""
        acc = prepend_nonempty(acc, container_prefix <> ws)
        {acc, state} = put_nonempty_literal(drop_prefix(body, ws), state, acc)
        {acc, state, false}
    end
  end

  defp prepend_nonempty(acc, ""), do: acc
  defp prepend_nonempty(acc, prefix), do: [prefix | acc]

  defp put_nonempty_literal("", state, acc), do: {acc, state}
  defp put_nonempty_literal(text, state, acc), do: put_entry({:literal, text}, state, acc)

  defp put_entry(entry, state, acc) do
    key = "#{state.prefix}#{map_size(state.tokens)}X"
    {[key | acc], %{state | tokens: Map.put(state.tokens, key, entry)}}
  end

  defp parse_container_prefix(rest) do
    {prefix, body, quotes, steps} = take_container_markers(rest, [], 0, [])
    {IO.iodata_to_binary(prefix), body, {quotes, Enum.reverse(steps)}}
  end

  defp take_container_markers(rest, acc, quotes, steps) do
    case run_match(@quote_marker, rest) do
      marker when is_binary(marker) ->
        take_container_markers(drop_prefix(rest, marker), [acc, marker], quotes + 1, [:quote | steps])

      nil ->
        case run_match(@list_prefix, rest) do
          marker when is_binary(marker) ->
            width = byte_size(String.replace(marker, "\t", "    "))
            take_container_markers(drop_prefix(rest, marker), [acc, marker], quotes, [width | steps])

          nil ->
            {acc, rest, quotes, steps}
        end
    end
  end

  defp strip_continuation_prefix(line, {_quote_depth, steps}) do
    {prefix_io, body, q_count} = take_continuation_steps(line, steps, [], 0)
    {IO.iodata_to_binary(prefix_io), body, q_count}
  end

  defp take_continuation_steps(rest, [], acc, depth), do: {acc, rest, depth}

  defp take_continuation_steps(rest, [:quote | steps], acc, depth) do
    case run_match(@quote_marker, rest) do
      marker when is_binary(marker) ->
        take_continuation_steps(drop_prefix(rest, marker), steps, [acc, marker], depth + 1)

      nil ->
        {acc, rest, depth}
    end
  end

  defp take_continuation_steps(rest, [indent | steps], acc, depth) when is_integer(indent) do
    {indent_io, after_indent} = take_spaces(rest, indent, [])
    take_continuation_steps(after_indent, steps, [acc, indent_io], depth)
  end

  defp take_spaces(<<" ", tail::binary>>, rem, acc) when rem > 0, do: take_spaces(tail, rem - 1, [acc, " "])
  defp take_spaces(<<"\t", tail::binary>>, rem, acc) when rem >= 4, do: take_spaces(tail, rem - 4, [acc, "\t"])
  defp take_spaces(rest, _rem, acc), do: {acc, rest}

  defp count_newlines(binary), do: byte_size(binary) - byte_size(String.replace(binary, "\n", ""))

  defp split_first_line(binary) do
    case Regex.run(@line_break, binary, return: :index) do
      [{s, l} | _] -> {binary_part(binary, 0, s), binary_part(binary, s, l), drop_prefix(binary, s + l)}
      nil -> {binary, "", ""}
    end
  end

  defp drop_prefix(binary, prefix) when is_binary(prefix), do: drop_prefix(binary, byte_size(prefix))
  defp drop_prefix(binary, size), do: binary_part(binary, size, byte_size(binary) - size)

  defp run_match(regex, binary), do: List.first(Regex.run(regex, binary) || [])

  defp render_node(text, tokens, mode) when is_binary(text), do: render_text(text, tokens, mode)

  defp render_node({"pre", _, [{"code", _, lines, _}], _}, tokens, _mode) do
    ["<pre><code>", Enum.map(lines, &render_node(&1, tokens, :literal)), "\n</code></pre>"]
  end

  defp render_node({"code", _, c, _}, t, _m), do: ["<code>", Enum.map(c, &render_node(&1, t, :literal)), "</code>"]

  defp render_node({"ol", attrs, children, _}, tokens, mode) do
    ["<ol", ordered_list_attributes(attrs), ">", Enum.map(children, &render_node(&1, tokens, mode)), "</ol>"]
  end

  defp render_node({"li", _, c, _}, t, m), do: ["<li>", render_list_item(c, t, m), "</li>"]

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
    normalized = url |> String.trim() |> String.downcase() |> String.replace(~r/[\x00-\x20]+/u, "")
    normalized == "" or Enum.any?(@safe_url_prefixes, &String.starts_with?(normalized, &1))
  end
end
