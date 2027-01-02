defmodule ServiceRadar.Logging.SnmpSerializedJson do
  @moduledoc false

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.TextMask
  alias ServiceRadar.Notifications.Grouping

  @serialized_marker_pattern ~r/snmp|1\.3\.6\.1\.6\.3\.18\.1\.4\.0|"community["\\]|community (?:name|string)/i
  @json_open ["{", "["]
  @ws [?\s, ?\t, ?\n, ?\r]
  @string_token ~r/"(?:[^"\\]++|\\.)*+"/s
  @cut_hex ~r/\A[0-9a-f]{16}\z/
  @container_keys ~w(alert alert_snapshot alerts event event_summary events items log logs)
  @summary_keys ~w(title description group_summary)
  @metadata_rendered_keys ~w(dedupe_key last_dedupe_key)

  @type purpose :: :body | :stored | :copy | :alert
  @type rendered_state :: :root | :rendered | :container | :metadata | :skip

  @type span ::
          {:complete, non_neg_integer(), pos_integer(), term()}
          | {:unclosed | :ambiguous, non_neg_integer(), non_neg_integer()}

  @spec candidate?(String.t()) :: boolean()
  def candidate?(text) do
    :binary.match(text, @json_open) != :nomatch and
      Regex.match?(@serialized_marker_pattern, text)
  end

  @spec serialized_form?(String.t()) :: boolean()
  def serialized_form?(text) when is_binary(text) do
    trimmed = String.trim_leading(text)
    byte_size(trimmed) >= 2 and json_start?(trimmed, 0, byte_size(trimmed))
  end

  @spec has_json?(String.t()) :: boolean()
  def has_json?(text) when is_binary(text), do: has_json_object?(text, 0, byte_size(text))
  def has_json?(_value), do: false

  @spec scan_spans(String.t(), boolean()) :: [span()]
  def scan_spans(text, markers_only? \\ true),
    do: scan_spans(text, 0, byte_size(text), markers_only?, 0, [])

  # Walk the decoded object in source order. Each key and string leaf consumes
  # one quoted token, including leaves that stay unchanged. Equal values in
  # different branches therefore never share a range.
  @spec changed_ranges(String.t(), term()) :: [TextMask.range()]
  def changed_ranges(slice, redacted) do
    case Jason.decode(slice, objects: :ordered_objects, floats: :decimals) do
      {:ok, ordered} ->
        tokens = Regex.scan(@string_token, slice, return: :index)
        {[], ranges} = changed_leaves(slice, ordered, redacted, {tokens, []})
        TextMask.merge(ranges)

      {:error, _} ->
        []
    end
  end

  defp changed_leaves(slice, %Jason.OrderedObject{} = object, clean, acc) do
    fields = if is_map(clean), do: clean, else: %{}

    Enum.reduce(object, acc, fn {key, value}, {[_key | tokens], ranges} ->
      # Forwarded varbinds drop the raw copy when their value is masked.
      replacement = Map.get(fields, key, if(key == "raw", do: SecretRedaction.redacted()))
      changed_leaves(slice, value, replacement, {tokens, ranges})
    end)
  end

  defp changed_leaves(slice, [value | tail], [clean | rest], acc),
    do: changed_leaves(slice, tail, rest, changed_leaves(slice, value, clean, acc))

  defp changed_leaves(slice, [value | tail], _clean, acc),
    do: changed_leaves(slice, tail, nil, changed_leaves(slice, value, nil, acc))

  defp changed_leaves(slice, value, clean, {[[{at, size}] | tokens], ranges})
       when is_binary(value) do
    {tokens, leaf_ranges(slice, value, clean, at + 1, size - 2) ++ ranges}
  end

  defp changed_leaves(_slice, _value, _clean, acc), do: acc

  defp leaf_ranges(slice, value, clean, start, size) do
    cond do
      value == clean or not is_binary(clean) or size == 0 ->
        []

      clean == SecretRedaction.redacted() ->
        [{start, size}]

      true ->
        raw = binary_part(slice, start, size)

        for {offset, length} <- map_decoded_ranges(raw, relative_mask_ranges(value, clean)),
            do: {start + offset, length}
    end
  end

  @spec relative_mask_ranges(String.t(), String.t()) :: [TextMask.range()]
  def relative_mask_ranges(orig, clean) do
    case String.split(clean, SecretRedaction.redacted()) do
      [_unchanged] ->
        []

      [first | rest] ->
        if String.starts_with?(orig, first),
          do: match_pieces(orig, byte_size(first), rest, []),
          else: []
    end
  end

  defp match_pieces(orig, pos, [last], acc) do
    stop = byte_size(orig) - byte_size(last)

    if stop > pos and String.ends_with?(orig, last),
      do: Enum.reverse(maybe_add_range(orig, pos, stop - pos, acc)),
      else: []
  end

  defp match_pieces(orig, pos, ["" | rest], acc) do
    case :binary.match(orig, SecretRedaction.redacted(), scope: {pos, byte_size(orig) - pos}) do
      {found, _size} when found > pos ->
        match_pieces(orig, found, rest, maybe_add_range(orig, pos, found - pos, acc))

      _ ->
        []
    end
  end

  defp match_pieces(orig, pos, [piece | rest], acc) do
    case :binary.match(orig, piece, scope: {pos, byte_size(orig) - pos}) do
      {found, size} when found > pos ->
        match_pieces(orig, found + size, rest, maybe_add_range(orig, pos, found - pos, acc))

      _ ->
        []
    end
  end

  defp maybe_add_range(orig, pos, len, acc) do
    if binary_part(orig, pos, len) == SecretRedaction.redacted(),
      do: acc,
      else: [{pos, len} | acc]
  end

  defp map_decoded_ranges(_raw, []), do: []

  defp map_decoded_ranges(raw, ranges) do
    if :binary.match(raw, "\\") == :nomatch,
      do: ranges,
      else: map_ranges(raw, 0, 0, ranges, nil, [])
  end

  defp map_ranges(_rest, _raw_pos, _dec_pos, [], nil, acc), do: Enum.reverse(acc)

  defp map_ranges(rest, raw_pos, dec_pos, [{dec_start, dec_len} | more], open, acc)
       when open != nil and dec_pos >= dec_start + dec_len do
    map_ranges(rest, raw_pos, dec_pos, more, nil, [{open, raw_pos - open} | acc])
  end

  defp map_ranges(rest, raw_pos, dec_pos, [{dec_start, _dec_len} | _] = ranges, nil, acc)
       when dec_pos >= dec_start do
    map_ranges(rest, raw_pos, dec_pos, ranges, raw_pos, acc)
  end

  defp map_ranges(<<>>, raw_pos, _dec_pos, _ranges, open, acc) do
    acc = if open != nil and raw_pos > open, do: [{open, raw_pos - open} | acc], else: acc
    Enum.reverse(acc)
  end

  defp map_ranges(rest, raw_pos, dec_pos, ranges, open, acc) do
    {raw_step, dec_step, tail} = next_json_unit(rest)
    map_ranges(tail, raw_pos + raw_step, dec_pos + dec_step, ranges, open, acc)
  end

  defp next_json_unit(<<"\\u", h1, h2, h3, h4, "\\u", l1, l2, l3, l4, tail::binary>> = rest) do
    hi = :erlang.list_to_integer([h1, h2, h3, h4], 16)
    lo = :erlang.list_to_integer([l1, l2, l3, l4], 16)

    if hi in 0xD800..0xDBFF and lo in 0xDC00..0xDFFF do
      {12, 4, tail}
    else
      <<_::binary-size(6), rest6::binary>> = rest
      {6, utf8_size(hi), rest6}
    end
  end

  defp next_json_unit(<<"\\u", h1, h2, h3, h4, tail::binary>>),
    do: {6, utf8_size(:erlang.list_to_integer([h1, h2, h3, h4], 16)), tail}

  defp next_json_unit(<<"\\", _esc, tail::binary>>), do: {2, 1, tail}
  defp next_json_unit(<<_byte, tail::binary>>), do: {1, 1, tail}

  defp utf8_size(cp) when cp <= 0x7F, do: 1
  defp utf8_size(cp) when cp <= 0x7FF, do: 2
  defp utf8_size(_cp), do: 3

  # Map decoded byte ranges to the original tokens, even for repeated words or masks.
  @spec message_ranges(String.t(), (String.t() -> [TextMask.range()]), purpose()) ::
          [TextMask.range()]
  def message_ranges(slice, match, purpose), do: walk_rendered(slice, {:match, match}, purpose)

  @spec rendered_ranges(String.t(), purpose()) :: [TextMask.range()]
  def rendered_ranges(slice, purpose),
    do: slice |> walk_rendered(:tokens, purpose) |> Enum.reverse()

  @spec child_state(rendered_state(), term(), purpose()) :: rendered_state()
  def child_state(_state, _key, :alert), do: :rendered
  def child_state(:skip, _key, _purpose), do: :skip
  def child_state(:metadata, key, :copy) when key in @metadata_rendered_keys, do: :rendered
  def child_state(:metadata, "event_summary", :copy), do: :container
  def child_state(:metadata, _key, _purpose), do: :skip
  def child_state(_state, key, _purpose) when key in ~w(body message), do: :rendered
  def child_state(_, key, purpose) when purpose != :body and key in @summary_keys, do: :rendered

  # Only active inputs (:copy) restrict the containers around rendered fields.
  def child_state(_state, _key, purpose) when purpose in [:body, :stored], do: :container
  def child_state(_state, key, _purpose) when key in @container_keys, do: :container
  def child_state(_state, "metadata", :copy), do: :metadata
  def child_state(_state, _key, _purpose), do: :skip

  defp walk_rendered(slice, mode, purpose) do
    case Jason.decode(slice, objects: :ordered_objects, floats: :decimals) do
      {:ok, ordered} ->
        tokens = Regex.scan(@string_token, slice, return: :index)
        {[], ranges} = text_leaf(slice, :root, ordered, {mode, purpose}, {tokens, []})
        ranges

      _ ->
        []
    end
  end

  defp text_leaf(slice, state, %Jason.OrderedObject{} = object, {_, purpose} = ctx, acc) do
    Enum.reduce(object, acc, fn {key, value}, {[_key | tokens], ranges} ->
      text_leaf(slice, child_state(state, key, purpose), value, ctx, {tokens, ranges})
    end)
  end

  # An array inherits the rendering context of its parent, including a root body.
  defp text_leaf(slice, state, list, ctx, acc) when is_list(list),
    do: Enum.reduce(list, acc, &text_leaf(slice, state, &1, ctx, &2))

  defp text_leaf(slice, state, value, {mode, _}, {[[{at, size}] | tokens], ranges})
       when is_binary(value) do
    if state in [:root, :rendered] and size > 2 do
      found =
        case mode do
          :tokens ->
            [{at + 1, size - 2}]

          {:match, match} ->
            raw = binary_part(slice, at + 1, size - 2)

            for {pos, len} <- map_decoded_ranges(raw, TextMask.merge(match.(value))),
                do: {at + 1 + pos, len}
        end

      {tokens, found ++ ranges}
    else
      {tokens, ranges}
    end
  end

  defp text_leaf(_slice, _state, _value, _ctx, acc), do: acc

  defp has_json_object?(_text, pos, size) when pos >= size, do: false

  defp has_json_object?(text, pos, size) do
    case :binary.match(text, "{", scope: {pos, size - pos}) do
      :nomatch -> false
      {start, 1} -> json_object_at?(text, start, size)
    end
  end

  defp json_object_at?(text, start, size) do
    case skip_ws(text, start + 1, size) do
      nil -> false
      next -> :binary.at(text, next) == ?" or has_json_object?(text, start + 1, size)
    end
  end

  defp scan_spans(_text, pos, size, _markers_only?, _covered, acc) when pos >= size,
    do: Enum.reverse(acc)

  defp scan_spans(text, pos, size, markers_only?, covered, acc) do
    case :binary.match(text, @json_open, scope: {pos, size - pos}) do
      :nomatch -> Enum.reverse(acc)
      {start, 1} -> maybe_scan_span(text, start, size, markers_only?, covered, acc)
    end
  end

  defp maybe_scan_span(text, start, size, markers_only?, covered, acc) do
    if json_start?(text, start, size),
      do: handle_span(text, start, size, markers_only?, covered, acc),
      else: scan_spans(text, start + 1, size, markers_only?, covered, acc)
  end

  defp handle_span(text, start, size, markers_only?, covered, acc) do
    close = if :binary.at(text, start) == ?{, do: ?}, else: ?]

    case balance(text, start + 1, size, [close], false) do
      {:balanced, stop} ->
        decode_span(text, start, stop, size, markers_only?, covered, acc)

      {:unclosed, stop, stack, in_string?} ->
        detail = grouped_detail(text, start, stop)
        resume = detail || stop

        extent =
          if markers_only? and start >= covered and is_nil(detail),
            do: malformed_extent(text, stop, size, stack, in_string?),
            else: resume

        acc = if markers_only?, do: [{:unclosed, start, extent} | acc], else: acc
        scan_spans(text, resume, size, markers_only?, max(covered, extent), acc)
    end
  end

  defp decode_span(text, start, stop, size, markers_only?, covered, acc) do
    len = stop - start
    slice = binary_part(text, start, len)

    if markers_only? and not Regex.match?(@serialized_marker_pattern, slice) do
      scan_spans(text, stop, size, markers_only?, covered, acc)
    else
      case ExactJson.decode(slice) do
        {:ok, doc} when is_map(doc) or is_list(doc) ->
          acc = [{:complete, start, len, doc} | acc]
          scan_spans(text, stop, size, markers_only?, covered, acc)

        _ ->
          acc = if markers_only?, do: [{:ambiguous, start, stop} | acc], else: acc
          scan_spans(text, start + 1, size, markers_only?, covered, acc)
      end
    end
  end

  defp malformed_extent(_text, stop, size, _stack, _in_string?) when stop >= size, do: size

  defp malformed_extent(text, stop, size, stack, true) do
    if truncated_before?(text, stop) or grouped_line_at?(text, stop, size),
      do: stop,
      else: recover_balance(text, stop + 1, size, stack, true)
  end

  defp malformed_extent(text, stop, size, stack, false) do
    if cut_mark?(text, stop, size),
      do: stop,
      else: recover_balance(text, stop + 1, size, stack, false)
  end

  defp recover_balance(_text, pos, size, _stack, _in_string?) when pos >= size, do: size

  defp recover_balance(text, pos, size, stack, true) do
    case :binary.at(text, pos) do
      ?\\ when pos + 1 < size -> recover_balance(text, pos + 2, size, stack, true)
      ?\\ -> size
      ?" -> recover_balance(text, pos + 1, size, stack, false)
      byte when byte in [?\n, ?\r] -> malformed_extent(text, pos, size, stack, true)
      _ -> recover_balance(text, pos + 1, size, stack, true)
    end
  end

  defp recover_balance(text, pos, size, [expected | rest] = stack, false) do
    byte = :binary.at(text, pos)

    cond do
      cut_mark?(text, pos, size) -> pos
      byte == ?" -> recover_balance(text, pos + 1, size, stack, true)
      byte == ?{ -> recover_balance(text, pos + 1, size, [?} | stack], false)
      byte == ?[ -> recover_balance(text, pos + 1, size, [?] | stack], false)
      byte == expected and rest == [] -> pos + 1
      byte == expected -> recover_balance(text, pos + 1, size, rest, false)
      byte in [?\n, ?\r] and grouped_line_at?(text, pos, size) -> pos
      true -> recover_balance(text, pos + 1, size, stack, false)
    end
  end

  # Grouping preserves newlines in the title. Recover a document swallowed
  # by a cut title, but keep ordinary text like "wait... - pending" together.
  defp grouped_detail(text, start, stop) do
    detail =
      text
      |> :binary.matches(" - ", scope: {start, stop - start})
      |> Enum.find_value(fn {at, len} ->
        if truncated_before?(text, at) or Grouping.cut_member_text?(binary_part(text, 0, at)),
          do: at + len
      end)

    if detail && has_json_start?(text, detail, stop), do: detail
  end

  defp has_json_start?(text, pos, stop) when pos < stop do
    case :binary.match(text, @json_open, scope: {pos, stop - pos}) do
      :nomatch -> false
      {at, 1} -> json_start?(text, at, stop) or has_json_start?(text, at + 1, stop)
    end
  end

  defp has_json_start?(_text, _pos, _stop), do: false

  defp cut_mark?(text, pos, size) do
    (pos + 3 <= size and binary_part(text, pos, 3) == "...") or
      (pos + 17 <= size and :binary.at(text, pos) == ?# and
         binary_part(text, pos + 1, 16) =~ @cut_hex)
  end

  defp truncated_before?(text, pos),
    do: Enum.any?([3, 17], &(pos >= &1 and cut_mark?(text, pos - &1, pos)))

  defp grouped_line_at?(text, pos, size) do
    case skip_ws(text, pos, size) do
      nil -> false
      next -> next + 3 <= size and binary_part(text, next, 3) == "- ["
    end
  end

  defp json_start?(text, start, size) do
    case skip_ws(text, start + 1, size) do
      nil -> false
      next -> valid_open_follower?(:binary.at(text, start), :binary.at(text, next))
    end
  end

  defp valid_open_follower?(?{, byte), do: byte in [?", ?}]

  defp valid_open_follower?(?[, byte),
    do: byte in [?{, ?[, ?", ?], ?t, ?f, ?n, ?-] or byte in ?0..?9

  defp valid_open_follower?(_open, _byte), do: false

  defp skip_ws(_text, pos, size) when pos >= size, do: nil

  defp skip_ws(text, pos, size),
    do: if(:binary.at(text, pos) in @ws, do: skip_ws(text, pos + 1, size), else: pos)

  defp balance(_text, pos, size, stack, in_string?) when pos >= size,
    do: {:unclosed, size, stack, in_string?}

  defp balance(text, pos, size, stack, true) do
    case :binary.at(text, pos) do
      ?\\ when pos + 1 < size -> balance(text, pos + 2, size, stack, true)
      ?\\ -> {:unclosed, size, stack, true}
      ?" -> balance(text, pos + 1, size, stack, false)
      byte when byte in [?\n, ?\r] -> {:unclosed, pos, stack, true}
      _ -> balance(text, pos + 1, size, stack, true)
    end
  end

  defp balance(text, pos, size, [expected | rest] = stack, false) do
    byte = :binary.at(text, pos)

    cond do
      byte == ?" -> balance(text, pos + 1, size, stack, true)
      byte == ?{ -> balance(text, pos + 1, size, [?} | stack], false)
      byte == ?[ -> balance(text, pos + 1, size, [?] | stack], false)
      byte == expected and rest == [] -> {:balanced, pos + 1}
      byte == expected -> balance(text, pos + 1, size, rest, false)
      true -> balance_token(text, pos, size, byte, stack)
    end
  end

  defp balance_token(text, pos, size, byte, stack)
       when byte in [?\s, ?\t, ?\n, ?\r, ?:, ?,] or byte in ?0..?9,
       do: balance(text, pos + 1, size, stack, false)

  defp balance_token(text, pos, size, byte, stack) when byte in [?-, ?+, ?.] do
    if next_digit?(text, pos + 1, size),
      do: balance(text, pos + 1, size, stack, false),
      else: {:unclosed, pos, stack, false}
  end

  defp balance_token(text, pos, size, byte, stack) when byte in [?e, ?E] do
    if next_exponent?(text, pos + 1, size),
      do: balance(text, pos + 1, size, stack, false),
      else: {:unclosed, pos, stack, false}
  end

  defp balance_token(text, pos, size, byte, stack) when byte in [?t, ?f, ?n] do
    literal = %{?t => "true", ?f => "false", ?n => "null"}[byte]
    match_literal(text, pos, size, literal, stack)
  end

  defp balance_token(_text, pos, _size, _byte, stack), do: {:unclosed, pos, stack, false}

  defp next_digit?(text, pos, size), do: pos < size and :binary.at(text, pos) in ?0..?9

  defp next_exponent?(text, pos, size),
    do: pos < size and (:binary.at(text, pos) in ?0..?9 or :binary.at(text, pos) in [?+, ?-])

  defp match_literal(text, pos, size, literal, stack) do
    len = byte_size(literal)

    if pos + len <= size and binary_part(text, pos, len) == literal,
      do: balance(text, pos + len, size, stack, false),
      else: {:unclosed, pos, stack, false}
  end
end
