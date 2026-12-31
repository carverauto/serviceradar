defmodule ServiceRadar.Logging.SnmpSerializedTrap do
  @moduledoc false

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Logging.SnmpSerializedJson
  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.SnmpTrapRedaction
  alias ServiceRadar.Logging.TextMask

  @spec redact_string(String.t(), (term() -> term())) :: String.t()
  def redact_string(text, clean) when is_binary(text) do
    if SnmpSerializedJson.candidate?(text),
      do: text |> SnmpSerializedJson.scan_spans() |> apply_edits(text, clean),
      else: text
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
    SnmpSerializedJson.candidate?(text) and
      Enum.any?(SnmpSerializedJson.scan_spans(text), fn
        {:complete, _start, _len, doc} ->
          open_doc?(doc, scope)

        {kind, start, stop} when kind in [:unclosed, :ambiguous] ->
          unresolved_open?(binary_part(text, start, stop - start), scope)
      end)
  end

  def open?(_value, _scope), do: false

  @spec serialized_form?(String.t()) :: boolean()
  defdelegate serialized_form?(text), to: SnmpSerializedJson

  @spec has_json?(String.t()) :: boolean()
  defdelegate has_json?(text), to: SnmpSerializedJson

  # A log's attributes can supply the only evidence for the text in a JSON
  # body. Keep its rendered leaves for copies, even without a community key.
  @spec messages(String.t()) :: [String.t()]
  def messages(text) do
    for {:complete, _, _, doc} <- SnmpSerializedJson.scan_spans(text, false),
        leaf <- rendered_texts(doc),
        message <- [leaf | messages(leaf)],
        do: message
  end

  @spec rendered_texts(term()) :: [String.t()]
  def rendered_texts(value), do: rendered_texts_in(value, :root)

  defp rendered_texts_in(text, state) when is_binary(text) and state in [:root, :rendered],
    do: [text]

  defp rendered_texts_in(list, state) when is_list(list) and state != :skip,
    do: Enum.flat_map(list, &rendered_texts_in(&1, state))

  defp rendered_texts_in(map, state) when is_map(map) and not is_struct(map) and state != :skip do
    Enum.flat_map(map, fn {k, v} -> rendered_texts_in(v, body_child(state, k)) end)
  end

  defp rendered_texts_in(_value, _state), do: []

  @spec map_rendered_texts(term(), (String.t() -> String.t())) :: term()
  def map_rendered_texts(value, fun), do: map_rendered_in(value, :root, fun)

  defp map_rendered_in(text, state, fun) when is_binary(text) and state in [:root, :rendered],
    do: fun.(text)

  defp map_rendered_in(list, state, fun) when is_list(list) and state != :skip,
    do: Enum.map(list, &map_rendered_in(&1, state, fun))

  defp map_rendered_in(map, state, fun)
       when is_map(map) and not is_struct(map) and state != :skip do
    Map.new(map, fn {k, v} -> {k, map_rendered_in(v, body_child(state, k), fun)} end)
  end

  defp map_rendered_in(value, _state, _fun), do: value

  defp body_child(state, key), do: SnmpSerializedJson.child_state(state, key, :body)

  # Inside JSON, only decoded message bytes are eligible. A raw community
  # such as example[123] can still span one or more entire documents.
  @spec text_ranges(String.t(), map(), (String.t() -> [TextMask.range()])) :: [TextMask.range()]
  def text_ranges(text, snmp, plain),
    do: scoped_ranges(text, plain.(text), &SnmpTrapRedaction.ranges(&1, snmp), :body)

  @spec form_kind(String.t(), [TextMask.range()]) :: :plain | :rendered_json | :serialized_trap
  def form_kind(text, ranges) do
    if :binary.match(text, ["[", "{"]) == :nomatch do
      :plain
    else
      docs = complete_docs(text)
      outside = reject_inside_docs(ranges, docs)

      if length(outside) == length(ranges) do
        :plain
      else
        inside = ranges -- outside
        rendered = rendered_doc_ranges(text, docs, :body)

        if length(keep_inside(inside, rendered)) == length(inside),
          do: :rendered_json,
          else: :serialized_trap
      end
    end
  end

  @spec outside_docs(String.t(), [TextMask.range()]) :: [TextMask.range()]
  def outside_docs(text, ranges), do: reject_inside_docs(ranges, complete_docs(text))

  @spec scoped_copy_ranges(
          String.t(),
          [TextMask.range()],
          :plain | :rendered_json | :serialized_trap,
          SnmpSerializedJson.purpose(),
          (String.t() -> [TextMask.range()])
        ) :: [TextMask.range()]
  def scoped_copy_ranges(text, raw, :plain, purpose, decoded),
    do: scoped_ranges(text, raw, decoded, purpose)

  def scoped_copy_ranges(text, raw, :serialized_trap, purpose, decoded) do
    if String.contains?(text, "\\"),
      do: raw ++ decoded_doc_ranges(text, complete_docs(text), decoded, purpose),
      else: raw
  end

  def scoped_copy_ranges(text, raw, :rendered_json, purpose, decoded) do
    docs = complete_docs(text)
    rendered = rendered_doc_ranges(text, docs, purpose)

    reject_inside_docs(raw, docs) ++
      keep_inside(raw, rendered) ++ decoded_doc_ranges(text, docs, decoded, purpose)
  end

  defp scoped_ranges(text, raw, decoded, purpose) do
    docs = complete_docs(text)
    reject_inside_docs(raw, docs) ++ decoded_doc_ranges(text, docs, decoded, purpose)
  end

  defp complete_docs(text) do
    for {:complete, start, size, _} <- SnmpSerializedJson.scan_spans(text, false),
        do: {start, size}
  end

  defp reject_inside_docs(ranges, docs),
    do: ranges |> reject_inside(docs, &elem(&1, 0)) |> reject_inside(docs, fn {a, s} -> a + s end)

  defp decoded_doc_ranges(text, docs, decoded, purpose) do
    Enum.flat_map(docs, fn {start, size} ->
      text
      |> binary_part(start, size)
      |> SnmpSerializedJson.message_ranges(decoded, purpose)
      |> shift(start)
    end)
  end

  defp rendered_doc_ranges(text, docs, purpose) do
    Enum.flat_map(docs, fn {start, size} ->
      text
      |> binary_part(start, size)
      |> SnmpSerializedJson.rendered_ranges(purpose)
      |> shift(start)
    end)
  end

  defp keep_inside(_ranges, []), do: []

  defp keep_inside(ranges, containers) do
    {kept, _} =
      ranges
      |> Enum.sort()
      |> Enum.flat_map_reduce(containers, fn {at, size} = range, containers ->
        case Enum.drop_while(containers, fn {start, len} -> start + len <= at end) do
          [{start, len} | _] = rest when at >= start and at + size <= start + len ->
            {[range], rest}

          rest ->
            {[], rest}
        end
      end)

    kept
  end

  # Sweep ordered documents once per boundary. A match that starts or ends
  # strictly inside a document would leave a fragment of JSON behind.
  defp reject_inside(ranges, [], _edge), do: ranges

  defp reject_inside(ranges, docs, edge) do
    {kept, _} =
      ranges
      |> Enum.sort_by(edge)
      |> Enum.flat_map_reduce(docs, fn range, docs ->
        point = edge.(range)

        case Enum.drop_while(docs, fn {start, size} -> start + size <= point end) do
          [{start, _} | _] = rest when start < point -> {[], rest}
          rest -> {[range], rest}
        end
      end)

    kept
  end

  defp shift(ranges, 0), do: ranges
  defp shift(ranges, offset), do: for({at, size} <- ranges, do: {at + offset, size})

  @spec trap_texts(term(), :all | :traps) :: [tuple()]
  def trap_texts(value, scope \\ :all), do: value |> collect_trap_texts(scope) |> Enum.uniq()

  defp collect_trap_texts(value, scope) when is_map(value) and not is_struct(value),
    do: Enum.flat_map(value, fn {_key, nested} -> collect_trap_texts(nested, scope) end)

  defp collect_trap_texts(value, scope) when is_list(value),
    do: Enum.flat_map(value, &collect_trap_texts(&1, scope))

  defp collect_trap_texts(text, scope) when is_binary(text) do
    if SnmpSerializedJson.candidate?(text) do
      for {:complete, start, len, doc} <- SnmpSerializedJson.scan_spans(text),
          item <- span_items(binary_part(text, start, len), doc, scope),
          do: item
    else
      []
    end
  end

  defp collect_trap_texts(_value, _scope), do: []

  defp span_items(slice, doc, :traps) do
    clean = clean_for_scope(doc, :traps)
    own = if clean == doc, do: [], else: span_trap_texts(slice, doc, clean, :text, :traps)
    own ++ collect_trap_texts(doc, :traps)
  end

  defp span_items(slice, doc, :all) do
    clean_all = clean_for_scope(doc, :all)

    own =
      if clean_all == doc do
        []
      else
        clean_traps = clean_for_scope(doc, :traps)

        cond do
          clean_traps == doc ->
            span_trap_texts(slice, doc, clean_all, :all_text, :all)

          clean_traps == clean_all ->
            span_trap_texts(slice, doc, clean_all, :text, :all)

          true ->
            span_trap_texts(slice, doc, clean_all, :all_text, :all) ++
              span_trap_texts(slice, doc, clean_traps, :text, :traps)
        end
      end

    own ++ collect_trap_texts(doc, :all)
  end

  defp span_trap_texts(slice, doc, clean, tag, scope) do
    candidates = form_candidates(slice, doc, clean)

    forms =
      for {form, ranges} <- candidates, uniq: true, do: SnmpCopyForms.new(form, ranges, true)

    pairs = form_pairs(candidates)
    traps = doc |> trap_evidence(scope) |> span_traps(tag)
    if(forms == [], do: [], else: [{tag, forms, pairs}]) ++ traps
  end

  defp form_candidates(slice, doc, clean) do
    candidates =
      [slice, SnmpTrapRedaction.one_line(slice)]
      |> Enum.uniq()
      |> Enum.map(&{&1, SnmpSerializedJson.changed_ranges(&1, clean)})
      |> Enum.filter(fn {_form, ranges} -> ranges != [] end)

    if candidates == [] do
      canonical = ExactJson.encode!(doc)

      case SnmpSerializedJson.changed_ranges(canonical, clean) do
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

  defp span_traps(evidence, tag) do
    communities = SnmpTrapRedaction.trap_communities(evidence)

    shown =
      for detail <- serialized_details(evidence), detail in communities, do: {:trap, detail, nil}

    grouped =
      for community <- communities,
          SnmpGroupKey.left_without_trap(community) != [],
          do: {:trap, community, nil}

    custom =
      evidence
      |> serialized_texts()
      |> Enum.map(fn
        {:text, forms, pairs} -> {tag, forms, pairs}
        other -> other
      end)

    traps = Enum.uniq_by(shown ++ grouped, fn {:trap, community, _name} -> community end)
    Enum.uniq(traps ++ custom)
  end

  defp serialized_texts(value) when is_map(value) and not is_struct(value) do
    own =
      for snmp <- SnmpTrapRedaction.map_snmps(value),
          key <- ["body", "message"],
          text <- rendered_texts(value[key]),
          item <- SnmpTrapCopies.trap_texts(text, %{"snmp" => snmp}),
          do: item

    own ++ Enum.flat_map(value, fn {_key, nested} -> serialized_texts(nested) end)
  end

  defp serialized_texts(value) when is_list(value), do: Enum.flat_map(value, &serialized_texts/1)

  defp serialized_texts(_value), do: []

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

  # Each cleaner visits nested serialized values. Walking its result again doubles
  # the work at every level of an encoded summary.
  defp apply_edits(spans, text, clean) do
    edits =
      for {:complete, start, len, doc} <- spans,
          redacted = clean.(doc),
          redacted != doc do
        {start, len, encode_replacement(binary_part(text, start, len), redacted)}
      end

    if edits == [], do: text, else: splice(text, edits, 0, [])
  end

  defp encode_replacement(slice, redacted) do
    case SnmpSerializedJson.changed_ranges(slice, redacted) do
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

  defp open_doc?(doc, scope), do: clean_for_scope(doc, scope) != doc or open_trap_doc?(doc, scope)

  defp open_trap_doc?(value, scope) when is_map(value) and not is_struct(value) do
    unverified = unverified_doc_snmps(value, scope)

    open_own? =
      unverified != [] and
        (Enum.any?(
           ["body", "message"],
           fn key -> Enum.any?(rendered_texts(value[key]), &(not closed_text?(&1))) end
         ) or
           Enum.any?(
             unverified,
             &(is_binary(&1["detail"]) and
                 SnmpTrapCopies.open_trap_text?("snmp.detail=" <> &1["detail"]))
           ))

    open_own? or Enum.any?(value, fn {_key, nested} -> open_trap_doc?(nested, scope) end)
  end

  defp open_trap_doc?(value, scope) when is_list(value),
    do: Enum.any?(value, &open_trap_doc?(&1, scope))

  defp open_trap_doc?(value, scope) when is_binary(value), do: open?(value, scope)
  defp open_trap_doc?(_value, _scope), do: false

  defp unverified_doc_snmps(value, :all),
    do: Enum.reject(SnmpTrapRedaction.map_snmps(value), &SnmpTrapRedaction.trap?/1)

  defp unverified_doc_snmps(%{"event" => "trap", "snmp" => snmp}, :traps) when is_map(snmp),
    do: if(SnmpTrapRedaction.trap?(snmp), do: [], else: [snmp])

  defp unverified_doc_snmps(_value, :traps), do: []

  defp closed_text?(text),
    do: SnmpTrapCopies.bare_trap_text?(text) or SecretRedaction.community_marker?(text)

  defp unresolved_open?(fragment, scope) do
    if String.contains?(fragment, "{") and SnmpTrapRedaction.names_snmp_community?(fragment) and
         unresolved_scope_matches?(fragment, scope) do
      unresolved_has_open_value?(fragment)
    else
      false
    end
  rescue
    SystemLimitError -> true
  end

  defp unresolved_scope_matches?(_fragment, :all), do: true

  defp unresolved_scope_matches?(fragment, :traps) do
    String.contains?(fragment, SnmpTrapRedaction.community_oid()) or
      fragment =~ ~r/"event"\s*:\s*"trap"/i or
      fragment =~ ~r/"varbinds"\s*:\s*\[/i
  end

  defp unresolved_has_open_value?(fragment) do
    closed = ~S/(?:"\[REDACTED\](?:"|\.\.\.|#[0-9a-f]{16}|\s*(?:\z|\n))|null\b)/
    open_community = ~r/"community"\s*:\s*(?!#{closed})/i
    any_community = ~r/"community"\s*:/i
    open_detail = ~r/"detail"\s*:\s*(?!#{closed})/i

    String.contains?(fragment, SnmpTrapRedaction.community_oid()) or
      not (fragment =~ any_community) or
      fragment =~ open_community or
      fragment =~ open_detail or
      open_unresolved_text?(fragment)
  end

  defp open_unresolved_text?(fragment) do
    ~r/"(?:body|message)"\s*:\s*(?:null\b|"((?:[^"\\]++|\\.)*+)(?:"|\z)|(\S|\z))/i
    |> Regex.scan(fragment, capture: :all_but_first)
    |> Enum.any?(fn
      [] -> false
      [text] -> not closed_text?(text)
      [_, _non_string] -> true
    end)
  end
end
