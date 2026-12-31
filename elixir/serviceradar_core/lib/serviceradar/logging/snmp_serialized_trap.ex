defmodule ServiceRadar.Logging.SnmpSerializedTrap do
  @moduledoc false

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Logging.SnmpTrapRedaction
  alias ServiceRadar.Logging.TextMask

  @serialized_markers ["community", "1.3.6.1.6.3.18.1.4.0"]
  @json_open ["{", "["]
  @ws [?\s, ?\t, ?\n, ?\r]

  @spec redact_string(String.t(), (term() -> term())) :: String.t()
  def redact_string(text, clean) when is_binary(text) do
    if candidate?(text), do: text |> scan_spans() |> apply_edits(text, clean), else: text
  end

  def redact_string(value, _clean), do: value

  @spec redact_all(term(), (term() -> term())) :: term()
  def redact_all(value, clean) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, nested} -> {key, redact_all(nested, clean)} end)

  def redact_all(value, clean) when is_list(value), do: Enum.map(value, &redact_all(&1, clean))
  def redact_all(value, clean) when is_binary(value), do: redact_string(value, clean)
  def redact_all(value, _clean), do: value

  @spec open?(String.t(), :all | :traps) :: boolean()
  def open?(text, scope) when is_binary(text) do
    candidate?(text) and
      Enum.any?(scan_spans(text), fn
        {:complete, _start, _len, doc} -> clean_for_scope(doc, scope) != doc
        {:unclosed, start, stop} -> unclosed_open?(binary_part(text, start, stop - start), scope)
      end)
  end

  def open?(_value, _scope), do: false

  @spec serialized_form?(String.t()) :: boolean()
  def serialized_form?(text) when is_binary(text) do
    trimmed = String.trim_leading(text)
    byte_size(trimmed) >= 2 and json_start?(trimmed, 0, byte_size(trimmed))
  end

  @spec trap_texts(term(), :all | :traps) :: [tuple()]
  def trap_texts(value, scope \\ :all), do: value |> collect_trap_texts(scope) |> Enum.uniq()

  defp collect_trap_texts(value, scope) when is_map(value) and not is_struct(value),
    do: Enum.flat_map(value, fn {_key, nested} -> collect_trap_texts(nested, scope) end)

  defp collect_trap_texts(value, scope) when is_list(value),
    do: Enum.flat_map(value, &collect_trap_texts(&1, scope))

  defp collect_trap_texts(text, scope) when is_binary(text) do
    if candidate?(text) do
      for {:complete, start, len, doc} <- scan_spans(text),
          clean = clean_for_scope(doc, scope),
          clean != doc,
          item <- span_trap_texts(binary_part(text, start, len), doc, clean, scope),
          do: item
    else
      []
    end
  end

  defp collect_trap_texts(_value, _scope), do: []

  defp span_trap_texts(slice, doc, clean, scope) do
    candidates = form_candidates(slice, doc, clean)

    forms =
      for {form, ranges} <- candidates, uniq: true, do: SnmpCopyForms.new(form, ranges, true)

    pairs = form_pairs(candidates)
    traps = doc |> trap_evidence(scope) |> span_traps()
    if(forms == [], do: [], else: [{:text, forms, pairs}]) ++ traps
  end

  defp form_candidates(slice, doc, clean) do
    candidates =
      [slice, SnmpTrapRedaction.one_line(slice)]
      |> Enum.uniq()
      |> Enum.map(&{&1, changed_ranges(&1, doc, clean)})
      |> Enum.filter(fn {_form, ranges} -> ranges != [] end)

    if candidates == [] do
      canonical = ExactJson.encode!(doc)

      case changed_ranges(canonical, doc, clean) do
        [] -> []
        ranges -> [{canonical, ranges}]
      end
    else
      candidates
    end
  end

  defp form_pairs(candidates) do
    for {form, ranges} <- candidates,
        left = SecretRedaction.redact_text(form),
        redacted =
          SecretRedaction.redact_text(TextMask.mask(form, ranges, SecretRedaction.redacted())),
        left not in [form, redacted, SecretRedaction.withheld_text()],
        uniq: true,
        do: {left, redacted}
  end

  defp span_traps(evidence) do
    communities = SnmpTrapRedaction.trap_communities(evidence)

    shown =
      for detail <- serialized_details(evidence), detail in communities, do: {:trap, detail, nil}

    grouped =
      for community <- communities,
          SnmpGroupKey.left_without_trap(community) != [],
          do: {:trap, community, nil}

    Enum.uniq_by(shown ++ grouped, fn {:trap, community, _name} -> community end)
  end

  defp serialized_details(value) when is_map(value) and not is_struct(value) do
    own =
      case value["snmp"] do
        %{"detail" => detail} when is_binary(detail) -> [String.trim(detail)]
        _ -> []
      end

    own ++ Enum.flat_map(value, fn {_key, nested} -> serialized_details(nested) end)
  end

  defp serialized_details(value) when is_list(value),
    do: Enum.flat_map(value, &serialized_details/1)

  defp serialized_details(_value), do: []

  defp trap_evidence(doc, :all), do: doc
  defp trap_evidence(doc, :traps), do: only_serialized_traps(doc)

  defp only_serialized_traps(value) when is_map(value) and not is_struct(value) do
    explicit? = value["event"] == "trap"

    for {key, nested} <- value,
        key != "snmp" or (is_map(nested) and (explicit? or SnmpTrapRedaction.trap?(nested))),
        into: %{} do
      {key, only_serialized_traps(nested)}
    end
  end

  defp only_serialized_traps(value) when is_list(value),
    do: Enum.map(value, &only_serialized_traps/1)

  defp only_serialized_traps(value), do: value

  defp clean_for_scope(doc, :traps), do: SnmpTrapRedaction.redact_snmp_maps(doc, :serialized)
  defp clean_for_scope(doc, :all), do: SecretRedaction.redact_snmp_body(doc)

  defp apply_edits(spans, text, clean) do
    edits =
      for {:complete, start, len, doc} <- spans,
          redacted = clean.(doc),
          redacted != doc do
        {start, len, encode_replacement(binary_part(text, start, len), doc, redacted)}
      end

    if edits == [], do: text, else: splice(text, edits, 0, [])
  end

  defp encode_replacement(slice, doc, redacted) do
    case changed_ranges(slice, doc, redacted) do
      [] ->
        ExactJson.encode!(redacted)

      ranges ->
        masked = TextMask.mask(slice, ranges, SecretRedaction.redacted())

        if ExactJson.decode(masked) == {:ok, redacted},
          do: masked,
          else: ExactJson.encode!(redacted)
    end
  end

  defp splice(text, [], pos, acc),
    do: IO.iodata_to_binary([acc, binary_part(text, pos, byte_size(text) - pos)])

  defp splice(text, [{start, len, replacement} | rest], pos, acc) do
    splice(text, rest, start + len, [acc, binary_part(text, pos, start - pos), replacement])
  end

  defp changed_ranges(slice, doc, redacted) do
    doc
    |> changed_leaves(redacted, nil)
    |> Enum.flat_map(&leaf_ranges(slice, &1))
    |> TextMask.merge()
  end

  defp changed_leaves(same, same, _key), do: []

  defp changed_leaves(doc, redacted, _key) when is_map(doc) and is_map(redacted) do
    Enum.flat_map(doc, fn {k, v} ->
      case Map.fetch(redacted, k) do
        {:ok, clean} -> changed_leaves(v, clean, k)
        :error when k == "raw" and is_binary(v) -> [{k, v, SecretRedaction.redacted()}]
        :error -> []
      end
    end)
  end

  defp changed_leaves(doc, redacted, _key) when is_list(doc) and is_list(redacted) do
    doc
    |> Enum.zip(redacted)
    |> Enum.flat_map(fn {v, clean} -> changed_leaves(v, clean, nil) end)
  end

  defp changed_leaves(orig, clean, key) when is_binary(orig) and is_binary(clean) do
    if orig == clean or clean == SecretRedaction.withheld_text(),
      do: [],
      else: [{key, orig, clean}]
  end

  defp changed_leaves(_doc, _redacted, _key), do: []

  defp leaf_ranges(slice, {parent_key, orig, clean}) do
    encoded_orig = Jason.encode!(orig)
    inner_orig = binary_part(encoded_orig, 1, byte_size(encoded_orig) - 2)
    encoded_clean = Jason.encode!(clean)
    inner_clean = binary_part(encoded_clean, 1, byte_size(encoded_clean) - 2)

    case relative_mask_ranges(inner_orig, inner_clean) do
      [] ->
        []

      rel_ranges ->
        for value_start <- token_value_starts(slice, parent_key, encoded_orig),
            {rel_at, rel_size} <- rel_ranges,
            do: {value_start + rel_at, rel_size}
    end
  end

  defp token_value_starts(slice, nil, encoded_orig),
    do: for({at, _len} <- :binary.matches(slice, encoded_orig), do: at + 1)

  defp token_value_starts(slice, parent_key, encoded_orig) do
    key_token = Jason.encode!(parent_key)

    for {at, _len} <- :binary.matches(slice, encoded_orig),
        preceded_by_key?(slice, at, key_token),
        do: at + 1
  end

  defp preceded_by_key?(slice, at, key_token) do
    with colon when is_integer(colon) <- skip_ws_back(slice, at - 1),
         true <- :binary.at(slice, colon) == ?:,
         key_end when is_integer(key_end) <- skip_ws_back(slice, colon - 1),
         key_start = key_end - byte_size(key_token) + 1,
         true <- key_start >= 0 do
      binary_part(slice, key_start, byte_size(key_token)) == key_token
    else
      _ -> false
    end
  end

  defp skip_ws_back(_text, pos) when pos < 0, do: nil

  defp skip_ws_back(text, pos),
    do: if(:binary.at(text, pos) in @ws, do: skip_ws_back(text, pos - 1), else: pos)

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

  defp candidate?(text) do
    :binary.match(text, @serialized_markers) != :nomatch and
      :binary.match(text, @json_open) != :nomatch
  end

  defp scan_spans(text), do: scan_spans(text, 0, byte_size(text), [])
  defp scan_spans(_text, pos, size, acc) when pos >= size, do: Enum.reverse(acc)

  defp scan_spans(text, pos, size, acc) do
    case :binary.match(text, @json_open, scope: {pos, size - pos}) do
      :nomatch -> Enum.reverse(acc)
      {start, 1} -> maybe_scan_span(text, start, size, acc)
    end
  end

  defp maybe_scan_span(text, start, size, acc) do
    if json_start?(text, start, size),
      do: handle_span(text, start, size, acc),
      else: scan_spans(text, start + 1, size, acc)
  end

  defp handle_span(text, start, size, acc) do
    close = if :binary.at(text, start) == ?{, do: ?}, else: ?]

    case balance(text, start + 1, size, [close], false) do
      {:balanced, stop} ->
        decode_span(text, start, stop, size, acc)

      {:unclosed, stop} ->
        scan_spans(text, max(stop, start + 1), size, [{:unclosed, start, stop} | acc])
    end
  end

  defp decode_span(text, start, stop, size, acc) do
    len = stop - start
    slice = binary_part(text, start, len)

    if :binary.match(slice, @serialized_markers) == :nomatch do
      scan_spans(text, stop, size, acc)
    else
      case ExactJson.decode(slice) do
        {:ok, doc} when is_map(doc) or is_list(doc) ->
          scan_spans(text, stop, size, [{:complete, start, len, doc} | acc])

        _ ->
          scan_spans(text, start + 1, size, acc)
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

  defp unclosed_open?(fragment, scope) do
    if String.contains?(fragment, "{") and SnmpTrapRedaction.names_snmp_community?(fragment) and
         unclosed_scope_matches?(fragment, scope) do
      unclosed_has_open_value?(fragment)
    else
      false
    end
  rescue
    SystemLimitError -> true
  end

  defp unclosed_scope_matches?(_fragment, :all), do: true

  defp unclosed_scope_matches?(fragment, :traps) do
    String.contains?(fragment, SnmpTrapRedaction.community_oid()) or
      fragment =~ ~r/"event"\s*:\s*"trap"/i or
      fragment =~ ~r/"varbinds"\s*:\s*\[/i
  end

  defp unclosed_has_open_value?(fragment) do
    closed = ~S/(?:"\[REDACTED\](?:"|\.\.\.|#[0-9a-f]{16}|\s*(?:\z|\n))|null\b)/
    open_community = ~r/"community"\s*:\s*(?!#{closed})/i
    any_community = ~r/"community"\s*:/i
    open_detail = ~r/"detail"\s*:\s*(?!#{closed})/i

    String.contains?(fragment, SnmpTrapRedaction.community_oid()) or
      not (fragment =~ any_community) or
      fragment =~ open_community or
      fragment =~ open_detail
  end
end
