defmodule ServiceRadar.Logging.SnmpSerializedJson do
  @moduledoc false

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.TextMask

  @serialized_markers ["community", "1.3.6.1.6.3.18.1.4.0"]
  @json_open ["{", "["]
  @ws [?\s, ?\t, ?\n, ?\r]
  @string_token ~r/"(?:[^"\\]++|\\.)*+"/s

  @type span ::
          {:complete, non_neg_integer(), pos_integer(), term()}
          | {:unclosed | :ambiguous, non_neg_integer(), non_neg_integer()}

  @spec candidate?(String.t()) :: boolean()
  def candidate?(text) do
    :binary.match(text, @serialized_markers) != :nomatch and
      :binary.match(text, @json_open) != :nomatch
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
    do: scan_spans(text, 0, byte_size(text), markers_only?, [])

  @spec protected_ranges(String.t()) :: [TextMask.range()]
  def protected_ranges(text) when is_binary(text) do
    if :binary.match(text, @json_open) != :nomatch do
      for {:complete, start, len, _doc} <- scan_spans(text, false),
          range <- protected_span_ranges(text, start, len),
          do: range
    else
      []
    end
  end

  def protected_ranges(_value), do: []

  # Walk the decoded object in source order. Each key and string leaf consumes
  # one quoted token, including leaves that stay unchanged. Equal values in
  # different branches therefore never share a range.
  @spec changed_ranges(String.t(), term()) :: [TextMask.range()]
  def changed_ranges(slice, redacted) do
    case Jason.decode(slice, objects: :ordered_objects, floats: :decimals) do
      {:ok, ordered} ->
        tokens = Regex.scan(@string_token, slice, return: :index)
        {[], ranges} = changed_leaves(ordered, redacted, {tokens, []})
        TextMask.merge(ranges)

      {:error, _} ->
        []
    end
  end

  defp changed_leaves(%Jason.OrderedObject{} = object, clean, acc) do
    fields = if is_map(clean), do: clean, else: %{}

    Enum.reduce(object, acc, fn {key, value}, {[_key | tokens], ranges} ->
      # Forwarded varbinds drop the raw copy when their value is masked.
      replacement = Map.get(fields, key, if(key == "raw", do: SecretRedaction.redacted()))
      changed_leaves(value, replacement, {tokens, ranges})
    end)
  end

  defp changed_leaves([value | tail], [clean | rest], acc),
    do: changed_leaves(tail, rest, changed_leaves(value, clean, acc))

  defp changed_leaves([value | tail], _clean, acc),
    do: changed_leaves(tail, nil, changed_leaves(value, nil, acc))

  defp changed_leaves(value, clean, {[[{at, size}] | tokens], ranges}) when is_binary(value) do
    {tokens, leaf_ranges(value, clean, at + 1, size - 2) ++ ranges}
  end

  defp changed_leaves(_value, _clean, acc), do: acc

  defp leaf_ranges(value, clean, start, size) do
    cond do
      value == clean or not is_binary(clean) or size == 0 ->
        []

      clean == SecretRedaction.redacted() ->
        [{start, size}]

      true ->
        original = string_contents(value)

        for {offset, length} <- relative_mask_ranges(original, string_contents(clean)),
            byte_size(original) == size,
            do: {start + offset, length}
    end
  end

  defp string_contents(value) do
    encoded = Jason.encode!(value)
    binary_part(encoded, 1, byte_size(encoded) - 2)
  end

  defp relative_mask_ranges(orig, clean) do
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
      do: Enum.reverse([{pos, stop - pos} | acc]),
      else: []
  end

  defp match_pieces(orig, pos, [piece | rest], acc) do
    case :binary.match(orig, piece, scope: {pos, byte_size(orig) - pos}) do
      {found, size} when found > pos ->
        match_pieces(orig, found + size, rest, [{pos, found - pos} | acc])

      _ ->
        []
    end
  end

  defp protected_span_ranges(text, start, len) do
    slice = binary_part(text, start, len)

    case Jason.decode(slice, objects: :ordered_objects, floats: :decimals) do
      {:ok, ordered} ->
        tokens = Regex.scan(@string_token, slice, return: :index)
        {[], open} = open_text_leaves(ordered, start, {tokens, []})
        subtract_ranges({start, len}, open)

      {:error, _} ->
        [{start, len}]
    end
  end

  defp open_text_leaves(%Jason.OrderedObject{} = object, offset, acc) do
    Enum.reduce(object, acc, fn {key, value}, {[_key | tokens], open} ->
      open_text_leaf(key, value, offset, {tokens, open})
    end)
  end

  defp open_text_leaves([value | tail], offset, acc),
    do: open_text_leaves(tail, offset, open_text_leaf(nil, value, offset, acc))

  defp open_text_leaves(_value, _offset, acc), do: acc

  defp open_text_leaf(key, value, offset, {[[{at, size}] | tokens], open})
       when is_binary(value) do
    if key in ["body", "message"] and size > 2,
      do: {tokens, [{offset + at + 1, size - 2} | open]},
      else: {tokens, open}
  end

  defp open_text_leaf(_key, value, offset, acc)
       when is_struct(value, Jason.OrderedObject) or is_list(value),
       do: open_text_leaves(value, offset, acc)

  defp open_text_leaf(_key, _value, _offset, acc), do: acc

  defp subtract_ranges({span_start, span_len}, open_ranges) do
    span_end = span_start + span_len

    {pos, acc} =
      open_ranges
      |> Enum.sort()
      |> Enum.reduce({span_start, []}, fn {open_at, open_len}, {pos, acc} ->
        acc = if open_at > pos, do: [{pos, open_at - pos} | acc], else: acc
        {max(pos, open_at + open_len), acc}
      end)

    acc = if span_end > pos, do: [{pos, span_end - pos} | acc], else: acc
    Enum.reverse(acc)
  end

  defp has_json_object?(_text, pos, size) when pos >= size, do: false

  defp has_json_object?(text, pos, size) do
    case :binary.match(text, "{", scope: {pos, size - pos}) do
      :nomatch ->
        false

      {start, 1} ->
        case skip_ws(text, start + 1, size) do
          nil ->
            false

          next ->
            if :binary.at(text, next) == ?",
              do: true,
              else: has_json_object?(text, start + 1, size)
        end
    end
  end

  defp scan_spans(_text, pos, size, _markers_only?, acc) when pos >= size, do: Enum.reverse(acc)

  defp scan_spans(text, pos, size, markers_only?, acc) do
    case :binary.match(text, @json_open, scope: {pos, size - pos}) do
      :nomatch -> Enum.reverse(acc)
      {start, 1} -> maybe_scan_span(text, start, size, markers_only?, acc)
    end
  end

  defp maybe_scan_span(text, start, size, markers_only?, acc) do
    if json_start?(text, start, size),
      do: handle_span(text, start, size, markers_only?, acc),
      else: scan_spans(text, start + 1, size, markers_only?, acc)
  end

  defp handle_span(text, start, size, markers_only?, acc) do
    close = if :binary.at(text, start) == ?{, do: ?}, else: ?]

    case balance(text, start + 1, size, [close], false) do
      {:balanced, stop} ->
        decode_span(text, start, stop, size, markers_only?, acc)

      {:unclosed, stop} ->
        scan_spans(
          text,
          max(stop, start + 1),
          size,
          markers_only?,
          [{:unclosed, start, stop} | acc]
        )
    end
  end

  defp decode_span(text, start, stop, size, markers_only?, acc) do
    len = stop - start
    slice = binary_part(text, start, len)

    if markers_only? and :binary.match(slice, @serialized_markers) == :nomatch do
      scan_spans(text, stop, size, markers_only?, acc)
    else
      case ExactJson.decode(slice) do
        {:ok, doc} when is_map(doc) or is_list(doc) ->
          scan_spans(text, stop, size, markers_only?, [{:complete, start, len, doc} | acc])

        _ ->
          acc = if markers_only?, do: [{:ambiguous, start, stop} | acc], else: acc
          scan_spans(text, start + 1, size, markers_only?, acc)
      end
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

  defp balance(_text, pos, size, _stack, _in_string?) when pos >= size, do: {:unclosed, size}

  defp balance(text, pos, size, stack, true) do
    case :binary.at(text, pos) do
      ?\\ when pos + 1 < size -> balance(text, pos + 2, size, stack, true)
      ?\\ -> {:unclosed, size}
      ?" -> balance(text, pos + 1, size, stack, false)
      byte when byte in [?\n, ?\r] -> {:unclosed, pos}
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
      else: {:unclosed, pos}
  end

  defp balance_token(text, pos, size, byte, stack) when byte in [?e, ?E] do
    if next_exponent?(text, pos + 1, size),
      do: balance(text, pos + 1, size, stack, false),
      else: {:unclosed, pos}
  end

  defp balance_token(text, pos, size, ?t, stack),
    do: match_literal(text, pos, size, "true", stack)

  defp balance_token(text, pos, size, ?f, stack),
    do: match_literal(text, pos, size, "false", stack)

  defp balance_token(text, pos, size, ?n, stack),
    do: match_literal(text, pos, size, "null", stack)

  defp balance_token(_text, pos, _size, _byte, _stack), do: {:unclosed, pos}

  defp next_digit?(text, pos, size), do: pos < size and :binary.at(text, pos) in ?0..?9

  defp next_exponent?(text, pos, size),
    do: pos < size and (:binary.at(text, pos) in ?0..?9 or :binary.at(text, pos) in [?+, ?-])

  defp match_literal(text, pos, size, literal, stack) do
    len = byte_size(literal)

    if pos + len <= size and binary_part(text, pos, len) == literal,
      do: balance(text, pos + len, size, stack, false),
      else: {:unclosed, pos}
  end
end
