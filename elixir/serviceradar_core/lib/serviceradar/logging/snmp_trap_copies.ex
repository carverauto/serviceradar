defmodule ServiceRadar.Logging.SnmpTrapCopies do
  @moduledoc """
  Redacts an SNMP community in texts that repeat a trap.

  An alert, a notification or another event can repeat a trap's text, or hold a
  value of it in the group key of an alert rule. Such a copy has no varbind that
  says which part is the community. `trap_texts/2` reads that from the trap itself,
  and `redact_copies/2` applies it to the copy.

  A copy is known by the words around the community:

    * behind the words that the trap daemon and the bundled rule write
      (`SNMP trap <oid> from <address>: `), or behind `snmp.detail=` in a group key,
      it is redacted in front of everything that ServiceRadar itself appends to such
      a text, and up to the place where ServiceRadar cut it. Other text can follow only
      behind the words of a trap with the same OID, because the text of another trap can
      begin with the same word;
    * the value behind `snmp.community=` in a group key is always a community, so
      it is redacted whatever follows. `SecretRedaction.redact_text/1` alone cannot
      tell where a value with a space or a comma ends, and what it left is redacted
      as well;
    * the text of a custom rule can be short, so only the whole of it identifies a
      copy, or its beginning where ServiceRadar cut a longer text: a title, a text in a
      grouped notification or a deduplication key.

  `ServiceRadar.Logging.SnmpCopyForms` says how a copy can show the community.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpCopyForms
  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Logging.SnmpSerializedJson
  alias ServiceRadar.Logging.SnmpSerializedTrap
  alias ServiceRadar.Logging.SnmpTrapRedaction
  alias ServiceRadar.Logging.TextMask
  alias ServiceRadar.Notifications.Grouping
  alias ServiceRadar.Observability.EventTitle

  @typedoc """
  What identifies the copies of a trap's text:

    * `{:trap, community, name}` - the community, and `SNMP trap <oid>` when the
      trap's own text showed the community behind it.
    * `{:text, forms, pairs}` - custom or serialized trap text and its redacted variants.
    * `{:all_text, forms, pairs}` - variants that may also mask operator settings.
      Only the `:all` scope uses them.
  """
  @type trap_text ::
          {:trap, String.t(), String.t() | nil}
          | {:text | :all_text, [SnmpCopyForms.t()], [{String.t(), String.t()}]}

  # The text of a trap in a log and in an event, and where each keeps the trap's attributes.
  @trap_places [{"body", ["attributes"]}, {"message", ["unmapped", "log_attributes"]}]

  # The words that name a trap, as the trap daemon and the bundled rule write them: with its
  # OID, its address or both. The same words before anything else are the text of a custom rule.
  # A template can join them to others with any character but a letter or digit.
  @oid " \\.?\\d+(?:\\.\\d+)+"
  @from " from (?:\\d+(?:\\.\\d+){3}|[[:xdigit:]]*:[[:xdigit:]]*:[[:xdigit:]:.]*(?:%[\\w.\\-]+)?)"
  @trap_words "SNMP trap(?:#{@oid}(?:#{@from})?|#{@from})"
  @trap_head "SNMP trap(?:#{@oid})?#{@from}: "

  @doc "Splits a trap's text behind the words that name the trap. Those are never a community."
  @spec split_trap_words(String.t()) :: {String.t(), String.t()}
  def split_trap_words(text) do
    case Regex.run(~r/\A#{@trap_words}(?:: |\z)/, text) do
      [words] -> {words, binary_part(text, byte_size(words), byte_size(text) - byte_size(words))}
      nil -> {"", text}
    end
  end

  @doc """
  Redacts what the text of a trap calls a community, as a device reports a refused one. Only
  a text behind the trap's address is one: an operator can have entered every other.
  """
  @spec redact_named(String.t()) :: String.t()
  def redact_named(value) do
    SecretRedaction.withhold_at_limit(fn ->
      value |> String.split("\n") |> Enum.map_join("\n", &redact_named_line/1)
    end)
  end

  defp redact_named_line(line) do
    case TextMask.apart_matches(line, ~r/#{@trap_head}/) do
      [{at, _size} | _more] ->
        <<before::binary-size(^at), text::binary>> = line
        before <> SecretRedaction.redact_refused_community(text)

      [] ->
        line
    end
  end

  # The words up to the OID: traps of one kind show the same varbind.
  defp trap_name(words) do
    case Regex.run(~r/\ASNMP trap(?: \S+)?(?= from |: |\z)/, words) do
      [name] -> name
      nil -> nil
    end
  end

  @doc """
  What identifies the copies of a trap: of its text, when its attributes show a
  community in it, and of a community that text redaction does not remove whole.
  """
  @spec trap_texts(term(), term()) :: [trap_text()]
  def trap_texts(text, %{"snmp" => snmp} = attrs)
      when (is_list(text) or (is_map(text) and not is_struct(text))) and is_map(snmp) do
    case SnmpSerializedTrap.rendered_texts(text) do
      [] -> trap_texts(nil, attrs)
      texts -> texts |> Enum.flat_map(&trap_texts(&1, attrs)) |> Enum.uniq()
    end
  end

  def trap_texts(text, %{"snmp" => snmp}) when is_map(snmp) do
    text = if is_binary(text), do: text, else: ""
    communities = SnmpTrapRedaction.communities(snmp)
    {words, rest} = split_trap_words(text)
    own_text = if words != "", do: String.trim(rest)
    detail = if is_binary(snmp["detail"]), do: String.trim(snmp["detail"])

    shown =
      for {shown, name} <- [{own_text, trap_name(words)}, {detail, nil}],
          shown in communities,
          do: {:trap, shown, name}

    grouped =
      for community <- SnmpTrapRedaction.communities(Map.take(snmp, ["community"])),
          SnmpGroupKey.left_without_trap(community) != [],
          do: {:trap, community, nil}

    known = Enum.uniq_by(shown ++ grouped, fn {:trap, community, _name} -> community end)

    if own_text in communities or SnmpTrapRedaction.word_ranges(text, snmp) == [],
      do: known,
      else: known ++ custom_text(text, snmp)
  end

  def trap_texts(_text, _attributes), do: []

  # A text with no words of its own beside the community is nothing to know a copy by.
  defp custom_text(text, snmp) do
    # A copy may have been through text or serialized redaction already.
    variants =
      Enum.uniq([
        text,
        SecretRedaction.redact_text(text),
        SnmpSerializedTrap.redact_string(text, &SecretRedaction.redact_snmp_body/1)
      ])

    known = Enum.flat_map(variants ++ SnmpSerializedTrap.messages(text), &forms(&1, snmp))

    forms =
      for {form, ranges, cut?} <- known, own_words?(form, ranges), uniq: true do
        SnmpCopyForms.new(form, ranges, cut?)
      end

    pairs =
      for {form, ranges, _cut?} <- known,
          own_words?(form, ranges),
          left = SecretRedaction.redact_text(form),
          redacted = SecretRedaction.redact_text(mask(form, ranges)),
          left not in [form, redacted, SecretRedaction.withheld_text()],
          uniq: true,
          do: {left, redacted}

    if forms == [], do: [], else: [{:text, forms, pairs}]
  end

  # The whole text, its one line and the text of a title can be cut elsewhere as well.
  defp forms(text, snmp) do
    whole = String.trim(text)
    line = SnmpTrapRedaction.one_line(text)
    # The title of a text with fields shows one of them.
    title_text = EventTitle.title_text(text) || ""
    title = EventTitle.cut(title_text)
    kept = if title == title_text, do: title, else: String.replace_suffix(title, "...", "")
    member = Grouping.member_text(whole)

    [
      {whole, SnmpTrapRedaction.ranges(whole, snmp), true},
      {line, SnmpTrapRedaction.ranges(line, snmp), true},
      {title_text, SnmpTrapRedaction.ranges(title_text, snmp), true},
      {title, cut_ranges(title_text, kept, snmp), false},
      {member, cut_ranges(whole, member, snmp), false}
    ]
  end

  defp own_words?(form, ranges),
    do:
      ranges != [] and form != SecretRedaction.withheld_text() and
        longest_words(mask(form, ranges)) != ""

  defp mask(form, ranges), do: TextMask.mask(form, ranges, SecretRedaction.redacted())

  # A long title is cut, and so is a text in a grouped notification, possibly inside of the
  # community. What is left has to hold the words that any other cut copy has to hold.
  defp cut_ranges(text, kept, snmp) do
    with true <- kept != text and String.starts_with?(text, kept),
         [_ | _] = ranges <- SnmpTrapRedaction.ranges(text, snmp),
         true <- text |> SnmpCopyForms.new(ranges, true) |> SnmpCopyForms.cut_copy?(kept) do
      cut_at(ranges, byte_size(kept))
    else
      _no_copy -> []
    end
  end

  defp cut_at(ranges, length),
    do: for({at, size} <- ranges, at < length, do: {at, min(size, length - at)})

  @doc "The words by which a statement finds the copies of custom texts. They hold no credential."
  @spec copy_words([trap_text()]) :: [String.t()]
  def copy_words(trap_texts) do
    for {kind, forms, pairs} <- trap_texts,
        kind in [:text, :all_text],
        word <- copy_words(forms, pairs),
        word not in [nil, ""],
        uniq: true,
        do: word
  end

  # A serialized trap can share a document with unrelated credentials. SQL
  # only needs a fixed marker before the first mask, even for a cut copy.
  # Keep exact form and pair comparisons in memory.
  @json_markers [~s("community"), ~s("snmp"), ~s("detail"), ~s("value"), ~s("raw"), "{", "["]
  defp copy_words(forms, pairs) do
    Enum.flat_map(forms, &form_copy_words/1) ++ Enum.flat_map(pairs, &pair_copy_words/1)
  end

  defp form_copy_words({[{prefix, _} | _], _, cut} = form) do
    text = SnmpCopyForms.text(form)

    if SnmpSerializedTrap.has_json?(text) do
      cut_words =
        case cut do
          {words, _} -> safe_non_json_words(words)
          nil -> []
        end

      cut_words ++ document_markers(prefix, text)
    else
      cut_words =
        case cut do
          {words, _} -> [safe_words(words)]
          nil -> []
        end

      [form |> SnmpCopyForms.redacted() |> safe_words() | cut_words]
    end
  end

  defp pair_copy_words({left, redacted}) do
    if SnmpSerializedTrap.has_json?(left) or SnmpSerializedTrap.has_json?(redacted) do
      document_markers(redacted, redacted)
    else
      [safe_words(redacted)]
    end
  end

  defp safe_non_json_words(words) do
    if SnmpSerializedTrap.has_json?(words), do: [], else: [safe_words(words)]
  end

  defp safe_words(text), do: text |> SecretRedaction.redact_text() |> longest_words()

  defp document_markers(prefix, text) do
    marker =
      Enum.find(@json_markers, &String.contains?(prefix, &1)) ||
        Enum.find(@json_markers, &String.contains?(text, &1))

    List.wrap(marker)
  end

  defp longest_words(redacted) do
    redacted
    |> String.split(SecretRedaction.redacted())
    |> Enum.map(&String.trim/1)
    |> Enum.max_by(&byte_size/1)
  end

  @doc "Whether a text holds the words of a trap followed by a text that is not redacted."
  @spec open_trap_text?(String.t()) :: boolean()
  def open_trap_text?(text) do
    open = "(?=\\s*+(?!#{marker()})\\S)"

    open?(text, ~r/snmp\.detail=#{open}/) or
      TextMask.apart_matches(text, ~r/#{@trap_words}: #{open}/) != []
  rescue
    SystemLimitError -> true
  end

  defp marker, do: "(?i:#{Regex.escape(SecretRedaction.redacted())})"

  # A text that is too large for the pattern was not checked.
  defp open?(text, pattern) do
    text =~ pattern
  rescue
    SystemLimitError -> true
  end

  @doc "Whether a trap's own text has nothing behind the words that name the trap."
  @spec bare_trap_text?(String.t()) :: boolean()
  def bare_trap_text?(text), do: open?(text, ~r/\A\s*(?:#{@trap_words})?:?\s*\z/)

  @doc """
  The keys of `map` that hold the text of a trap, each with the attributes that carry its
  varbinds or its community. An event keeps the attributes of the log it was made from. A
  document can hold the attributes one level deeper, as readers accept them. The text can be
  missing: the attributes still tell what a copy in another row is.
  """
  @spec trap_places(map()) :: [{String.t(), map()}]
  def trap_places(map) do
    for {key, path} <- @trap_places,
        %{"snmp" => snmp} = attributes <- [unwrap(nested(map, path))],
        is_map(snmp),
        SnmpTrapRedaction.trap?(snmp) or SnmpTrapRedaction.communities(snmp) != [],
        do: {key, attributes}
  end

  defp nested(value, path) do
    Enum.reduce(path, value, fn key, value -> if is_map(value), do: Map.get(value, key) end)
  end

  defp unwrap(%{"attributes" => %{"snmp" => _snmp} = nested}), do: nested
  defp unwrap(attributes), do: attributes

  @doc """
  Masks the community where a string in `value` repeats one of `trap_texts`, also
  where the copy is cut short, as in an alert title. The text and the attributes of a
  trap in `value` are no copy: its own varbinds tell what they are.

  In values that are still used (`:traps`), a group key or a group value counts only where
  the alert engine wrote it.
  """
  @spec redact_copies(term(), [trap_text()], :all | :traps) :: term()
  def redact_copies(value, trap_texts, scope \\ :all) do
    # A whole text first, and a community before another one that it begins with.
    trap_texts
    |> Enum.sort_by(fn
      {:all_text, _forms, _pairs} -> 0
      {:text, _forms, _pairs} -> 1
      {:trap, community, _name} -> {2, -byte_size(community)}
    end)
    |> Enum.reduce(value, &redact_copy(&2, &1, scope))
  end

  defp redact_copy(value, trap_text, scope, ctx \\ :root)

  defp redact_copy(value, {:all_text, _forms, _pairs}, :traps, _ctx), do: value

  defp redact_copy(value, {:all_text, forms, pairs}, scope, ctx),
    do: redact_copy(value, {:text, forms, pairs}, scope, ctx)

  defp redact_copy(value, trap_text, scope, ctx) when is_map(value) and not is_struct(value) do
    texts = for {k, _} <- trap_places(value), is_binary(value[k]) or is_list(value[k]), do: k

    Map.new(value, fn {key, nested} ->
      cond do
        key == "snmp" and is_map(nested) -> {key, nested}
        key in texts -> {key, nested}
        alert_group?(ctx, value, key) -> {key, redact_entry(key, nested, trap_text)}
        scope == :traps -> {key, redact_copy(nested, trap_text, :traps, trap_context(ctx, key))}
        true -> {key, redact_entry(key, nested, trap_text)}
      end
    end)
  end

  defp redact_copy(value, trap_text, scope, ctx) when is_list(value),
    do: Enum.map(value, &redact_copy(&1, trap_text, scope, ctx))

  defp redact_copy(value, {:trap, community, name}, scope, _ctx) when is_binary(value) do
    SecretRedaction.withhold_at_limit(fn ->
      places = places(value, scope)
      forms = if places != [], do: community_forms(community)
      [before | ends] = Enum.map(places, &elem(&1, 0)) ++ [byte_size(value)]

      copies =
        for {{words_at, size}, ends_at} <- Enum.zip(places, ends) do
          at = words_at + size
          words = binary_part(value, words_at, size)
          text = binary_part(value, at, ends_at - at)
          [words, redact_start({value, at}, text, words, forms, name)]
        end

      IO.iodata_to_binary([binary_part(value, 0, before) | copies])
    end)
  end

  defp redact_copy(value, {:text, _forms, _pairs}, :traps, ctx)
       when is_binary(value) and ctx not in [:root, :rendered],
       do: value

  defp redact_copy(value, {:text, forms, pairs}, scope, _ctx) when is_binary(value),
    do: SnmpCopyForms.redact_text(value, forms, pairs, scope)

  defp redact_copy(value, _trap_text, _scope, _ctx), do: value

  defp alert_group?(ctx, map, key), do: ctx != :skip and SnmpGroupKey.alert_group?(map, key)

  defp trap_context(ctx, _key) when ctx in [:skip, :serviceradar], do: :skip
  defp trap_context(:version, "metadata"), do: :metadata
  defp trap_context(:version, _key), do: :skip
  defp trap_context(:metadata, "serviceradar"), do: :serviceradar
  defp trap_context(:metadata, key), do: SnmpSerializedJson.child_state(:metadata, key, :copy)
  defp trap_context(:root, "input_values"), do: :input_values
  defp trap_context(:root, key) when key in ~w(changes version_action_inputs), do: :version

  defp trap_context(:root, key) when key in ~w(note reason dedupe_key last_dedupe_key),
    do: :rendered

  defp trap_context(:input_values, key) when key in ["note", "reason"], do: :rendered
  defp trap_context(_ctx, key), do: SnmpSerializedJson.child_state(:root, key, :copy)

  # The words behind which `value` can show the community of a trap. In a value that is still
  # used, an operator can have entered a name like the ones of a group key.
  defp places(value, :all) do
    names = ~r/snmp\.(?:detail|community)=/ |> Regex.scan(value, return: :index) |> List.flatten()
    Enum.sort(TextMask.apart_matches(value, ~r/#{@trap_words}: /) ++ names)
  end

  defp places(value, :traps) do
    heads = TextMask.apart_matches(value, ~r/#{@trap_head}/)
    Enum.sort(heads ++ SnmpGroupKey.alert_value_places(value))
  end

  # The group values of an alert hold as a pair what its group key holds as "snmp.detail=...".
  defp redact_entry(key, value, trap_text) when is_binary(key) and is_binary(value) do
    if String.ends_with?(key, ["snmp.detail", "snmp.community"]) do
      prefix = key <> "="
      String.replace_prefix(redact_copy(prefix <> value, trap_text, :all), prefix, "")
    else
      redact_copy(value, trap_text, :all)
    end
  end

  defp redact_entry(_key, value, trap_text), do: redact_copy(value, trap_text, :all)

  # The community can begin with blanks, which are missing where a text was trimmed. `text`
  # begins at a place in the whole value, which shows where it was cut.
  defp redact_start({value, at}, text, words, forms, name) do
    trimmed = String.trim_leading(text)
    trimmed_at = at + byte_size(text) - byte_size(trimmed)

    redact_community({value, at}, text, words, forms, name) ||
      redact_community({value, trimmed_at}, trimmed, words, forms, name) || text
  end

  # How a text shows a community, and how a group key shows it after another redaction.
  defp community_forms(community) do
    forms = Enum.uniq([community, SnmpTrapRedaction.one_line(community)])
    {forms, forms ++ Enum.flat_map(forms, &SnmpGroupKey.left_without_trap/1)}
  end

  defp redact_community({value, at}, text, words, {forms, group_key_forms}, name) do
    group_key? = words == SnmpGroupKey.prefix()
    same_trap? = name != nil and trap_name(words) == name
    forms = if group_key?, do: group_key_forms, else: forms
    # In a text that names a trap of another kind, a dash can be a part of that trap's text.
    dash = if other_trap?(trap_name(words), name), do: "", else: "| - "

    size =
      Enum.find_value(forms, fn form ->
        whole =
          value
          |> SnmpCopyForms.whole_lengths(at, form)
          |> Enum.filter(&(&1 <= byte_size(text)))
          |> Enum.find_value(fn size ->
            cond do
              ends?(binary_part(text, size, byte_size(text) - size), dash) -> size
              group_key? -> SnmpGroupKey.shown_size(text, size)
              same_trap? and TextMask.apart?(text, {0, size}) -> size
              true -> nil
            end
          end)

        whole || cut_size(value, at, form)
      end)

    if size && size <= byte_size(text),
      do: SecretRedaction.redacted() <> binary_part(text, size, byte_size(text) - size)
  end

  defp cut_size(value, at, form) do
    # A form can begin with a marker, which is redacted already.
    marker = SecretRedaction.redacted()
    redacted = if String.starts_with?(form, marker), do: byte_size(marker), else: 0
    size = Enum.max(SnmpCopyForms.cut_lengths(value, at, form), fn -> 0 end)
    if size > redacted, do: size
  end

  # What follows a copy: nothing, the next line, the next group value, the count of a grouped
  # notification or of an alert rule, or the detail behind the title in a notification's summary.
  defp ends?(rest, dash), do: rest =~ ~r/\A\s*(?:\z|\n|\||#{SnmpGroupKey.appended()}#{dash})/

  defp other_trap?(words, name),
    do: words != name and Enum.all?([words, name], &(&1 not in [nil, "SNMP trap"]))
end
