defmodule ServiceRadar.Logging.SnmpTrapRedaction do
  @moduledoc """
  Removes the SNMP community, a device credential, from SNMP trap log records.

  A trap carries its community in the message header, and a trap forwarded by a
  proxy also carries it in the snmpTrapCommunity varbind (RFC 3584). An earlier
  trap rule stored the header value as `snmp.community` and copied the varbind's
  text into the trap's `snmp.detail` and the end of its body. The varbind text
  is matched in the form that rule extracted (the text after the value's type,
  with its trailing whitespace) and in the trimmed form the trap daemon used. A
  custom rule can place the community anywhere in the text, so it is also masked
  where it is a whole word. Matching skips the `SNMP trap <oid> from <address>: `
  prefix and longer values from other varbinds, where a common word such as
  `public` need not identify a community. Inside embedded JSON objects, this
  rule applies to decoded strings in `body` and `message`, including strings
  in arrays under those fields.

  `SnmpSerializedTrap` also recognizes JSON embedded in strings within nested
  records, including group keys and notification summaries. Collect the original
  trap text before masking so copies in other fields can still be identified.

  `ServiceRadar.Logging.SecretRedaction` is the public entry point; this module
  holds the parts that exist only for SNMP traps.

  `ServiceRadar.Logging.SnmpTrapCopies` redacts the texts of other rows that repeat a
  trap's text.
  """

  alias ServiceRadar.Logging.ExactJson
  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpGroupKey
  alias ServiceRadar.Logging.SnmpSerializedTrap
  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.TextMask

  # snmpTrapCommunity.0, in both spellings of a numeric OID.
  @snmp_trap_community_oids ["1.3.6.1.6.3.18.1.4.0", ".1.3.6.1.6.3.18.1.4.0"]

  # Single-pass ASCII case-insensitive pre-filters (no downcase copy on large JSON blobs).
  @snmp_redaction_trigger ~r/snmp|1\.3\.6\.1\.6\.3\.18\.1\.4\.0|community (?:name|string)/i
  @document_marker_pattern ~r/snmp|1\.3\.6\.1\.6\.3\.18\.1\.4\.0|group_|"community["\\]|community (?:name|string)/i

  # Where a record holds the text of a trap.
  @text_keys ["body", "message"]
  @plain_text_keys ["body", "message", "title", "description"]

  @doc false
  @spec community_oid() :: String.t()
  def community_oid, do: hd(@snmp_trap_community_oids)

  @doc false
  @spec redact_serialized(String.t(), (term() -> term())) :: String.t()
  def redact_serialized(text, redact) when is_binary(text),
    do: SnmpSerializedTrap.redact_string(text, redact)

  @doc false
  # Whether a text that cannot be decoded may hold an SNMP community.
  @spec names_snmp_community?(String.t()) :: boolean()
  def names_snmp_community?(text) do
    text = String.downcase(text)

    String.contains?(text, community_oid()) or
      (String.contains?(text, "community") and String.contains?(text, "snmp"))
  end

  defp document_candidate?(text) when is_binary(text) do
    String.starts_with?(String.trim_leading(text), ["{", "["]) and
      Regex.match?(@document_marker_pattern, text)
  end

  defp may_need_snmp_redaction?(value) when is_binary(value),
    do: Regex.match?(@snmp_redaction_trigger, value)

  defp may_need_snmp_redaction?(value) when is_map(value) and not is_struct(value) do
    Enum.any?(value, fn {key, nested} ->
      may_need_snmp_redaction_key?(key) or may_need_snmp_redaction?(nested)
    end)
  end

  defp may_need_snmp_redaction?([head | _] = value) when is_integer(head) do
    case :unicode.characters_to_binary(value) do
      text when is_binary(text) -> may_need_snmp_redaction?(text)
      _ -> Enum.any?(value, &may_need_snmp_redaction?/1)
    end
  rescue
    ArgumentError -> Enum.any?(value, &may_need_snmp_redaction?/1)
  end

  defp may_need_snmp_redaction?(value) when is_list(value),
    do: Enum.any?(value, &may_need_snmp_redaction?/1)

  defp may_need_snmp_redaction?(_value), do: false

  defp may_need_snmp_redaction_key?(key) when is_binary(key),
    do: Regex.match?(@snmp_redaction_trigger, key)

  defp may_need_snmp_redaction_key?(key) when is_atom(key),
    do: key |> Atom.to_string() |> may_need_snmp_redaction?()

  defp may_need_snmp_redaction_key?(key) when is_list(key), do: may_need_snmp_redaction?(key)

  defp may_need_snmp_redaction_key?(_key), do: false

  @doc false
  # Comes before the redaction of the text as such, which removes a community with a space or a
  # comma only in part, so that nothing knows the rest any more.
  @spec redact_record(term()) :: term()
  def redact_record(record) when is_map(record) and not is_struct(record) do
    if may_need_snmp_redaction?(record) do
      {decoded, encoded_originals} = decode_document_fields(record)
      trap_texts = record_trap_texts(decoded)

      redacted =
        decoded
        |> redact_record_traps()
        |> SnmpGroupKey.redact(decoded)
        |> SnmpSerializedTrap.redact_all(&SecretRedaction.redact_snmp_body/1)
        |> SnmpTrapCopies.redact_copies(trap_texts)
        |> SecretRedaction.redact_snmp_value()

      reencode_document_fields(redacted, decoded, encoded_originals)
    else
      record
    end
  end

  def redact_record(record) when is_binary(record) do
    if may_need_snmp_redaction?(record) do
      record |> SnmpGroupKey.redact(record) |> SecretRedaction.redact_snmp_body()
    else
      record
    end
  end

  def redact_record(record) when is_list(record) do
    if may_need_snmp_redaction?(record), do: Enum.map(record, &redact_record/1), else: record
  end

  def redact_record(record), do: record

  defp record_trap_texts(decoded) do
    structured = structured_trap_texts(decoded)
    known = for {:trap, community, _name} <- structured, do: community

    extra_traps =
      for community <- trap_communities(decoded) -- known,
          do: {:trap, community, nil}

    Enum.uniq(structured ++ extra_traps ++ SnmpSerializedTrap.trap_texts(decoded, :all))
  end

  defp structured_trap_texts(value) when is_map(value) and not is_struct(value) do
    direct = if trap?(value["snmp"]), do: [value["snmp"]], else: []

    own =
      for snmp <- direct ++ own_traps(value),
          text <- own_texts(value),
          item <- SnmpTrapCopies.trap_texts(text, %{"snmp" => snmp}),
          do: item

    own ++ Enum.flat_map(value, fn {_key, nested} -> structured_trap_texts(nested) end)
  end

  defp structured_trap_texts(value) when is_list(value),
    do: Enum.flat_map(value, &structured_trap_texts/1)

  defp structured_trap_texts(_value), do: []

  @doc false
  @spec map_snmps(term()) :: [map()]
  def map_snmps(record) when is_map(record) and not is_struct(record) do
    direct = if is_map(record["snmp"]), do: [record["snmp"]], else: []
    direct ++ own_traps(record)
  end

  def map_snmps(_record), do: []

  @doc false
  @spec redact_map_trap_texts(term()) :: term()
  def redact_map_trap_texts(value) when is_map(value) and not is_struct(value) do
    Enum.reduce(map_snmps(value), value, &redact_trap_texts(&2, &1))
  end

  def redact_map_trap_texts(value), do: value

  defp own_traps(record) do
    unmapped = is_map(record["unmapped"]) && record["unmapped"]["log_attributes"]
    for attrs <- [record["attributes"], unmapped], snmp = extract_snmp(attrs), do: snmp
  end

  defp own_texts(record) do
    case Enum.flat_map(@text_keys, &SnmpSerializedTrap.rendered_texts(record[&1])) do
      [] -> [nil]
      texts -> texts
    end
  end

  defp decode_document_fields(record) do
    Enum.reduce(record, {%{}, %{}}, fn {key, value}, {decoded, originals} ->
      with false <- key in @plain_text_keys,
           true <- is_binary(value) and document_candidate?(value),
           {:ok, doc} when is_map(doc) or is_list(doc) <- ExactJson.decode(value) do
        {Map.put(decoded, key, doc), Map.put(originals, key, value)}
      else
        _ -> {Map.put(decoded, key, value), originals}
      end
    end)
  end

  defp reencode_document_fields(redacted, decoded, originals) when map_size(originals) == 0 do
    if redacted == decoded, do: decoded, else: redacted
  end

  defp reencode_document_fields(redacted, decoded, originals) do
    Enum.reduce(originals, redacted, fn {key, original}, acc ->
      expected = Map.get(decoded, key)

      case Map.fetch(acc, key) do
        {:ok, ^expected} -> Map.put(acc, key, original)
        {:ok, value} -> Map.put(acc, key, ExactJson.encode!(value))
        :error -> acc
      end
    end)
  end

  defp redact_record_traps(value) when is_map(value) and not is_struct(value) do
    value =
      value
      |> redact_attribute_traps()
      |> redact_event_unmapped_traps()

    Map.new(value, fn
      {"snmp", snmp} when is_map(snmp) -> {"snmp", snmp}
      {key, nested} -> {key, redact_record_traps(nested)}
    end)
  end

  defp redact_record_traps(value) when is_list(value), do: Enum.map(value, &redact_record_traps/1)

  defp redact_record_traps(value), do: value

  defp redact_attribute_traps(%{"attributes" => %{"snmp" => snmp} = attributes} = record)
       when is_map(snmp) do
    redacted = snmp |> redact_snmp_map() |> SecretRedaction.redact_snmp_body()
    redact_trap_texts(%{record | "attributes" => Map.put(attributes, "snmp", redacted)}, snmp)
  end

  defp redact_attribute_traps(
         %{"attributes" => %{"attributes" => %{"snmp" => snmp} = nested} = outer} = record
       )
       when is_map(snmp) do
    redacted = redact_attribute_traps(%{record | "attributes" => nested})
    %{redacted | "attributes" => Map.put(outer, "attributes", redacted["attributes"])}
  end

  defp redact_attribute_traps(record), do: record

  defp redact_event_unmapped_traps(
         %{"unmapped" => %{"log_attributes" => %{} = log_attrs} = unmapped} = record
       ) do
    case extract_snmp(log_attrs) do
      nil ->
        record

      snmp ->
        redacted_attrs = redact_attribute_traps(%{"attributes" => log_attrs})["attributes"]

        record
        |> Map.put("unmapped", Map.put(unmapped, "log_attributes", redacted_attrs))
        |> redact_trap_texts(snmp)
    end
  end

  defp redact_event_unmapped_traps(record), do: record

  defp extract_snmp(%{"snmp" => snmp}) when is_map(snmp), do: snmp
  defp extract_snmp(%{"attributes" => %{"snmp" => snmp}}) when is_map(snmp), do: snmp
  defp extract_snmp(_), do: nil

  @doc false
  # The text of a stored log row for a page that shows no more of the row. SRQL returns the
  # attributes as a map or as JSON text.
  @spec redact_log_text(map(), String.t()) :: String.t()
  def redact_log_text(log, text) do
    attributes = trap_attributes(log["attributes"]) || event_trap_attributes(log["unmapped"])
    record = %{"body" => text, "attributes" => attributes}
    record |> redact_record() |> Map.fetch!("body") |> SecretRedaction.redact_body()
  end

  defp event_trap_attributes(%{"log_attributes" => attrs}), do: trap_attributes(attrs)

  defp event_trap_attributes(unmapped) when is_binary(unmapped) do
    with true <- String.contains?(unmapped, ~s("snmp")),
         {:ok, decoded} when is_map(decoded) <- ExactJson.decode(unmapped) do
      event_trap_attributes(decoded)
    else
      _no_trap -> nil
    end
  end

  defp event_trap_attributes(_), do: nil

  defp trap_attributes(%{"attributes" => %{"snmp" => _} = nested}), do: nested

  defp trap_attributes(attributes) when is_binary(attributes) do
    with true <- String.contains?(attributes, ~s("snmp")),
         {:ok, decoded} when is_map(decoded) <- ExactJson.decode(attributes) do
      trap_attributes(decoded)
    else
      _no_trap -> nil
    end
  end

  defp trap_attributes(attributes), do: attributes

  @doc false
  @spec redact_snmp_map(map()) :: map()
  def redact_snmp_map(snmp) when is_map(snmp) do
    snmp
    |> Map.replace("community", SecretRedaction.redacted())
    |> redact_trap_text("detail", snmp)
  end

  @doc false
  # Redacts the traps and the group keys of alert rules in a value, at any depth, and nothing
  # else: another credential in it, or a community that an operator entered, can still be in use.
  @spec redact_traps(term()) :: term()
  def redact_traps(value) do
    value |> SnmpGroupKey.redact_alert_groups() |> redact_snmp_maps() |> redact_named()
  end

  defp redact_named(value) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, nested} -> {key, redact_named(nested)} end)

  defp redact_named(value) when is_list(value), do: Enum.map(value, &redact_named/1)

  defp redact_named(value) when is_binary(value) do
    value
    |> redact_serialized(&redact_snmp_maps(&1, :serialized))
    |> SnmpTrapCopies.redact_named()
  end

  defp redact_named(value), do: value

  @doc false
  # Redacts the traps in a value, at any depth.
  @spec redact_snmp_maps(term(), :document | :serialized) :: term()
  def redact_snmp_maps(value, form \\ :document)

  def redact_snmp_maps(value, form) when is_map(value) and not is_struct(value) do
    # A serialized trap can identify the event explicitly even when it has no varbinds.
    explicit? = form == :serialized and value["event"] == "trap"
    value = redact_explicit_trap_texts(value, explicit?)

    Map.new(value, fn {key, nested} ->
      if key == "snmp" and is_map(nested) and (explicit? or trap?(nested)) do
        {key, nested |> redact_snmp_map() |> SecretRedaction.redact_snmp_body()}
      else
        {key, redact_snmp_maps(nested, form)}
      end
    end)
  end

  def redact_snmp_maps(value, form) when is_list(value),
    do: Enum.map(value, &redact_snmp_maps(&1, form))

  def redact_snmp_maps(text, :serialized) when is_binary(text),
    do: redact_serialized(text, &redact_snmp_maps(&1, :serialized))

  def redact_snmp_maps(value, _form), do: value

  defp redact_explicit_trap_texts(value, explicit?) do
    direct =
      case value["snmp"] do
        snmp when is_map(snmp) -> if(explicit? or trap?(snmp), do: [snmp], else: [])
        _ -> []
      end

    nested = Enum.filter(own_traps(value), &trap?/1)
    Enum.reduce(direct ++ nested, value, &redact_trap_texts(&2, &1))
  end

  @doc false
  # An SNMP map alone could be operator configuration. Require a varbind list
  # when the map itself must identify the trap.
  @spec trap?(term()) :: boolean()
  def trap?(snmp), do: is_map(snmp) and is_list(snmp["varbinds"])

  @doc false
  # The value without the `snmp` maps that are no trap.
  @spec only_traps(term()) :: term()
  def only_traps(value) when is_map(value) and not is_struct(value) do
    for {key, nested} <- value, key != "snmp" or trap?(nested), into: %{} do
      {key, only_traps(nested)}
    end
  end

  def only_traps(value) when is_list(value), do: Enum.map(value, &only_traps/1)
  def only_traps(value), do: value

  @doc false
  @spec redact_varbind(term()) :: term()
  def redact_varbind(%{"oid" => oid, "value" => _} = varbind)
      when oid in @snmp_trap_community_oids,
      do: varbind |> Map.delete("raw") |> Map.put("value", SecretRedaction.redacted())

  def redact_varbind(value), do: value

  @doc false
  # The community values a trap carries, and each form of a forwarded varbind's text.
  @spec communities(map()) :: [String.t()]
  def communities(snmp) do
    community = if is_binary(snmp["community"]), do: [snmp["community"]], else: []
    varbinds = if is_list(snmp["varbinds"]), do: snmp["varbinds"], else: []

    forwarded =
      for %{"oid" => oid, "value" => value} <- varbinds,
          oid in @snmp_trap_community_oids and is_binary(value),
          extracted <- [extract_value_text(value)],
          text <- [value, String.trim(value), extracted, String.trim(extracted)],
          do: text

    (community ++ forwarded)
    |> Enum.flat_map(&[&1, one_line(&1)])
    |> Enum.reject(&(String.trim(&1) in ["", SecretRedaction.redacted()]))
    |> Enum.uniq()
  end

  @doc false
  # A title joins the words of a text by single spaces.
  @spec one_line(String.t()) :: String.t()
  def one_line(text), do: text |> String.split() |> Enum.join(" ")

  # The text after a value's type (`OCTET STRING: text`), as the earlier trap rule extracted it.
  defp extract_value_text(value) do
    case String.split(value, ":", parts: 2) do
      [type, text] when type != "" -> String.trim_leading(text)
      _no_type -> value
    end
  end

  defp community_varbind?(%{"oid" => oid}), do: oid in @snmp_trap_community_oids
  defp community_varbind?(_varbind), do: false

  defp redact_trap_texts(map, snmp),
    do: Enum.reduce(@text_keys, map, &redact_trap_text(&2, &1, snmp))

  defp redact_trap_text(map, key, snmp) do
    case map do
      %{^key => value}
      when is_binary(value) or (key in @text_keys and (is_list(value) or is_map(value))) ->
        %{map | key => SnmpSerializedTrap.map_rendered_texts(value, &mask_text(&1, snmp))}

      _other ->
        map
    end
  end

  defp mask_text(text, snmp),
    do:
      SecretRedaction.withhold_at_limit(fn ->
        TextMask.mask(text, ranges(text, snmp), SecretRedaction.redacted())
      end)

  @doc false
  # Where a trap's text holds its community. A word inside of a longer text that another varbind
  # shows is left out, because it says nothing about the community.
  @spec ranges(String.t(), map()) :: [TextMask.range()]
  def ranges(text, snmp), do: ranges(text, snmp, byte_size(text))

  @doc false
  # A custom rule can place it anywhere, but not in the words that name the trap.
  @spec word_ranges(String.t(), map()) :: [TextMask.range()]
  def word_ranges(text, snmp), do: ranges(text, snmp, nil)

  defp ranges(text, snmp, finish) do
    values = communities(snmp)
    {words, _rest} = SnmpTrapCopies.split_trap_words(text)

    plain = fn full ->
      found = TextMask.whole_words(full, values)
      ending = if finish == byte_size(full), do: end_ranges(full, values), else: []
      ending ++ Enum.filter(found, &(elem(&1, 0) >= byte_size(words)))
    end

    with [_ | _] <- values,
         [_ | _] = ranges <- SnmpSerializedTrap.text_ranges(text, snmp, plain) do
      shown = Enum.flat_map(shown_texts(snmp), &:binary.matches(text, &1))
      ranges |> Enum.sort() |> Enum.dedup() |> reject_inside(TextMask.merge(shown))
    end
  end

  # The bundled rule placed the community as the whole text or after the final ": ".
  defp end_ranges(text, values) do
    for community <- values,
        text == community or String.ends_with?(text, ": " <> community),
        do: {byte_size(text) - byte_size(community), byte_size(community)}
  end

  # Both lists are in the order of the text, so a sender cannot make this slow.
  defp reject_inside([{at, _} | _] = ranges, [{from, length} | shown]) when from + length <= at,
    do: reject_inside(ranges, shown)

  defp reject_inside([{at, size} | ranges], [{from, length} | _] = shown)
       when at >= from and at + size <= from + length and size < length,
       do: reject_inside(ranges, shown)

  defp reject_inside([range | ranges], shown), do: [range | reject_inside(ranges, shown)]
  defp reject_inside([], _shown), do: []

  defp shown_texts(snmp) do
    varbinds = if is_list(snmp["varbinds"]), do: snmp["varbinds"], else: []

    for %{"value" => value} = varbind when is_binary(value) <- varbinds,
        not community_varbind?(varbind),
        trimmed = value |> extract_value_text() |> String.trim(),
        trimmed != "",
        # A title shows it as one line.
        text <- [trimmed, one_line(trimmed)],
        uniq: true,
        do: text
  end

  @doc false
  # Every community in the `snmp` maps of a decoded document, at any depth.
  @spec trap_communities(term()) :: [String.t()]
  def trap_communities(value), do: value |> find_communities() |> Enum.uniq()

  defp find_communities(value) when is_map(value) and not is_struct(value) do
    own = if is_map(value["snmp"]), do: communities(value["snmp"]), else: []
    own ++ Enum.flat_map(value, fn {_key, nested} -> find_communities(nested) end)
  end

  defp find_communities(value) when is_list(value), do: Enum.flat_map(value, &find_communities/1)
  defp find_communities(_value), do: []
end
