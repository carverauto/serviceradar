defmodule ServiceRadar.Logging.SnmpGroupKey do
  @moduledoc """
  Redacts an SNMP community in the group key of an alert rule.

  A rule that groups by `snmp.community` writes its value into a text like
  `snmp.community=<value>|site=SITE01`. The value can hold a space or a separator, so
  its end is known only by what the text is:

    * a field that holds a group key, or a key made from one, such as `group_key` or
      `dedupe_key`. The value ends where the group values of the row show it, and without
      them in front of the next `|name=`;
    * the text of a rule without a message, `Stateful rule <name> triggered for <group
      key> (<count>)`. The value also ends in front of the count.

  In any other text, words like these can be an ordinary message, and only the general
  text redaction applies.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpTrapCopies
  alias ServiceRadar.Logging.TextMask

  @prefix "snmp.community="
  # What the alert engine and a grouped notification append to a text.
  @appended " \\(\\+\\d+ grouped\\)| \\(\\d+\\/\\d+ in \\d+s\\)"
  @name "[\\w.\\-]+"
  # What stands in front of a name in a group key that the alert engine wrote.
  @in_front "(?:\\A|[|:]|triggered for )(?:[\\w\\-]+\\.)*"
  # What the alert engine puts in front of the group key in an event's correlation id. A
  # template can join it to other text with any character but a letter or digit.
  @identity "stateful_rule:[^:\\s]+:"

  @doc "What stands in front of a community in a group key."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc "The pattern of a count that ServiceRadar appends to a text."
  @spec appended() :: String.t()
  def appended, do: @appended

  @doc """
  Redacts the communities in the group keys that `value` holds, at any depth. The group
  values in `record`, the row before any redaction, show where a community ends, whatever
  a template put behind it.
  """
  @spec redact(term(), term()) :: term()
  def redact(value, record) do
    # A promoted alert can retain the group values without the original trap's
    # attributes. They also identify copies in the title, description and summary.
    communities = group_communities(record)

    traps =
      for community <- communities,
          community != SecretRedaction.redacted(),
          do: {:trap, community, nil}

    value
    |> SnmpTrapCopies.redact_copies(traps)
    |> redact_known(communities)
    |> redact()
  end

  defp redact(value) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, nested} -> {key, redact_field(key, nested)} end)

  defp redact(value) when is_list(value), do: Enum.map(value, &redact/1)

  defp redact(value) when is_binary(value), do: replace_rule_texts(value, &mask/1)

  defp redact(value), do: value

  # A community in front of another one that it begins with.
  defp group_communities(record) do
    record
    |> group_values()
    |> Enum.flat_map(fn values ->
      for {key, value} <- values,
          community_name?(key),
          is_binary(value) and String.trim(value) != "",
          do: value
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
  end

  defp redact_known(value, []), do: value

  defp redact_known(value, communities) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {key, nested} -> {key, redact_known(nested, communities)} end)

  defp redact_known(value, communities) when is_list(value),
    do: Enum.map(value, &redact_known(&1, communities))

  defp redact_known(value, communities) when is_binary(value) do
    Enum.reduce(communities, value, fn community, value ->
      # The name can have others in front of it, as in `log_attributes.snmp.community`.
      ranges =
        for {at, size} <- :binary.matches(value, @prefix <> community),
            begins = at + byte_size(@prefix),
            text = binary_part(value, begins, byte_size(value) - begins),
            shown = shown_size(text, size - byte_size(@prefix)),
            do: {begins, shown}

      TextMask.mask(value, ranges, SecretRedaction.redacted())
    end)
  end

  defp redact_known(value, _communities), do: value

  @doc """
  How much of `text`, which stands behind `prefix/0` and begins with `size` bytes of a
  community, is redacted, or `nil` when it begins another word. Words of a template can follow,
  as in `blue::rule-1`. A longer word, as `blue-team` is, can be the community of another trap,
  so all of it counts, as text redaction would remove it.
  """
  @spec shown_size(String.t(), pos_integer()) :: pos_integer() | nil
  def shown_size(text, size) do
    # The next group value begins no part of it.
    [word] = Regex.run(~r/\A(?:(?!\|#{@name}=)[^\s,;&"'}\])>])*+/, text)

    cond do
      TextMask.whole_word?(text, {0, size}) -> size
      not TextMask.apart?(text, {0, size}) -> nil
      true -> max(size, byte_size(word))
    end
  end

  # The texts of rules without a message. A rule has one line, and its name is not looked for
  # behind the next one.
  defp replace_rule_texts(value, replace) do
    if String.contains?(value, @prefix),
      do: SecretRedaction.withhold_at_limit(fn -> Regex.replace(rule_text(), value, replace) end),
      else: value
  end

  defp rule_text do
    ~r/Stateful rule (?:(?!Stateful rule )[^\n])*? triggered for (?=#{@name}=)(?:(?!#{@appended})[^\n])+/
  end

  defp redact_field(key, value) when is_binary(value) do
    if group_key_field?(key),
      do: SecretRedaction.withhold_at_limit(fn -> mask(value) end),
      else: redact(value)
  end

  defp redact_field(_key, value), do: redact(value)

  defp group_key_field?(key) do
    is_binary(key) and
      (key == "correlation_uid" or String.ends_with?(key, ["group_key", "dedupe_key"]))
  end

  # Another community in the same key is a value of its own. The end of the text ends none,
  # because a key can have words behind it. A marker stays as it is: a template can have changed
  # its letters, and the key would not be the one of a repeated notification any more.
  defp mask(group_key, in_front \\ "") do
    Regex.replace(
      ~r/(#{in_front}snmp\.community=)(?!#{marker()}\|#{@name}=)(?:(?!snmp\.community=).)+?(?=\|#{@name}=)/s,
      group_key,
      "\\1" <> SecretRedaction.redacted()
    )
  end

  @doc """
  Redacts only the group keys and group values that the alert engine wrote, at any depth:

    * a `group_key` beside the `rule_id` or the `group_values` of its rule, and those
      values, all of them also with the prefix `incident_`;
    * a text `stateful_rule:<rule id>:<group key>`, also behind other text;
    * the text of a rule without a message.

  Any other value with such a name or text can be what an operator entered, and stays.
  """
  @spec redact_alert_groups(term()) :: term()
  def redact_alert_groups(value) when is_map(value) and not is_struct(value) do
    Map.new(value, fn {key, nested} ->
      case alert_group(value, key) do
        {:key, values} when is_binary(nested) -> {key, redact_group_key(nested, values)}
        :values when is_map(nested) -> {key, redact_group_values(nested)}
        _other -> {key, redact_alert_groups(nested)}
      end
    end)
  end

  def redact_alert_groups(value) when is_list(value), do: Enum.map(value, &redact_alert_groups/1)

  def redact_alert_groups(value) when is_binary(value) do
    case identities(value) do
      [{at, size} | _more] ->
        <<before::binary-size(^at), identity::binary-size(^size), group_key::binary>> = value
        redact_alert_groups(before) <> identity <> redact_group_key(group_key, %{})

      [] ->
        replace_rule_texts(value, &redact_group_key(&1, %{}))
    end
  end

  def redact_alert_groups(value), do: value

  @doc "Whether the alert engine wrote the value of `key` in `map` as a group key or group values."
  @spec alert_group?(map(), term()) :: boolean()
  def alert_group?(map, key), do: alert_group(map, key) != nil

  @doc "The places in `text` where a group key that the alert engine wrote shows a trap's value."
  @spec alert_value_places(String.t()) :: [{non_neg_integer(), pos_integer()}]
  def alert_value_places(text) do
    for {at, size} <- alert_texts(text),
        [{name_at, name_size}] <-
          Regex.scan(
            ~r/#{@in_front}\Ksnmp\.(?:detail|community)=/,
            binary_part(text, at, size),
            return: :index
          ),
        uniq: true,
        do: {at + name_at, name_size}
  end

  defp alert_texts(text) do
    identity = text |> identities() |> Enum.take(1)

    for({at, _size} <- identity, do: {at, byte_size(text) - at}) ++
      (rule_text() |> Regex.scan(text, return: :index) |> List.flatten())
  end

  defp identities(text), do: TextMask.apart_matches(text, ~r/#{@identity}/)

  defp alert_group(map, key) do
    Enum.find_value(["", "incident_"], fn prefix ->
      values = map[prefix <> "group_values"]

      cond do
        key == prefix <> "group_key" and (is_map(values) or is_map_key(map, prefix <> "rule_id")) ->
          {:key, if(is_map(values), do: values, else: %{})}

        key == prefix <> "group_values" and is_binary(map[prefix <> "group_key"]) ->
          :values

        true ->
          nil
      end
    end)
  end

  defp redact_group_values(values) do
    Map.new(values, fn {key, value} ->
      if community_name?(key), do: {key, SecretRedaction.redacted()}, else: {key, value}
    end)
  end

  defp community_name?(key), do: is_binary(key) and String.ends_with?(key, "snmp.community")

  # A template can have changed the letters of the marker.
  defp marker, do: "(?i:#{Regex.escape(SecretRedaction.redacted())})"

  # The `truncate` filter of a template can end inside of the marker.
  defp cut_marker do
    marker = SecretRedaction.redacted()

    beginnings =
      Enum.map_join((byte_size(marker) - 1)..1//-1, "|", fn size ->
        marker |> binary_part(0, size) |> Regex.escape()
      end)

    "(?i:#{beginnings})(?=\\.\\.\\.)"
  end

  # The group values show where a community ends. Without them it ends in front of the next
  # `|name=`, or at a character that ends a value for text redaction.
  defp redact_group_key(text, values) do
    known =
      for {key, value} <- values, community_name?(key), is_binary(value), do: @prefix <> value

    SecretRedaction.withhold_at_limit(fn ->
      text =
        Enum.reduce(known, text, &String.replace(&2, &1, @prefix <> SecretRedaction.redacted()))

      Regex.replace(
        ~r/#{@in_front}snmp\.community=(?!#{marker()})"?\K(?:(?!\|#{@name}=)[^\s,;&"'}\])>])+/,
        mask(text, @in_front),
        SecretRedaction.redacted()
      )
    end)
  end

  @doc """
  `group_key` without the words between a redacted community and the next `|name=`. That is
  all that the redaction of a group key does to one that was redacted before.
  """
  @spec without_words_behind(String.t()) :: String.t()
  def without_words_behind(group_key) do
    SecretRedaction.withhold_at_limit(fn ->
      Regex.replace(
        ~r/(snmp\.community=)(?:#{marker()}|#{cut_marker()})(?:(?!snmp\.community=).)+?(?=\|#{@name}=)/s,
        group_key,
        "\\1" <> SecretRedaction.redacted()
      )
    end)
  end

  @doc """
  What a redaction without the trap makes of `community` in a group key, when that is
  more than the marker.
  """
  @spec left_without_trap(String.t()) :: [String.t()]
  def left_without_trap(community) do
    key = @prefix <> community

    for @prefix <> left <- [
          SecretRedaction.redact_text(key),
          key |> mask() |> SecretRedaction.redact_text(),
          legacy_group_key(community)
        ],
        String.trim(left) != SecretRedaction.redacted(),
        uniq: true,
        do: left
  end

  # Earlier text masking stopped at the first apostrophe in a bare value.
  # Keep that rendering identifiable until its copies have been swept.
  defp legacy_group_key(community) do
    case String.split(community, "'", parts: 2) do
      [head, tail] when head != "" and tail != "" ->
        if SecretRedaction.redact_text(@prefix <> head) == @prefix <> SecretRedaction.redacted(),
          do: @prefix <> SecretRedaction.redacted() <> "'" <> tail

      _ ->
        nil
    end
  end

  @doc """
  The names by which the alert rules of a row grouped, as its group values show them.
  """
  @spec names(term()) :: [String.t()]
  def names(value), do: value |> group_values() |> Enum.flat_map(&Map.keys/1)

  defp group_values(value) when is_map(value) and not is_struct(value) do
    Enum.flat_map(value, fn {key, nested} ->
      if is_binary(key) and String.ends_with?(key, "group_values") and is_map(nested),
        do: [nested],
        else: group_values(nested)
    end)
  end

  defp group_values(value) when is_list(value), do: Enum.flat_map(value, &group_values/1)
  defp group_values(_value), do: []

  @doc """
  Whether `value` holds a group key with a community that is not redacted, or with a
  redaction followed by text of which nothing tells whether it belongs to the community.

  Only the end of the text, one of `names`, or a count at the end of a line shows that
  it does not.
  """
  @spec open?(term(), [String.t()]) :: boolean()
  def open?(value, names) when is_map(value) and not is_struct(value) do
    Enum.any?(value, fn {key, nested} ->
      if is_binary(nested) and group_key_field?(key),
        # The `json` filter of a template puts quotes around a key.
        do: open_text?(nested, "\"?\\s*\\z", names),
        else: open?(nested, names)
    end)
  end

  def open?(value, names) when is_list(value), do: Enum.any?(value, &open?(&1, names))

  def open?(value, names) when is_binary(value) do
    # A long title is cut with "...".
    end_of_line = "(?:\\.\\.\\.|#{@appended})(?:#{@appended})*\\s*(?:\\z|\\n)"

    String.contains?(value, @prefix) and
      value
      |> split_summary()
      |> open_text?("\\s*\\z|#{end_of_line}", names)
  end

  def open?(_value, _names), do: false

  # A line of a grouped notification holds the title of an alert and its description.
  defp split_summary(text),
    do: Regex.replace(~r/^(- \[[^\]\n]*\] [^\n]*?(?:#{@appended})) - /m, text, "\\1\n")

  defp open_text?(text, ending, names) do
    marker = marker()

    ~r/snmp\.community=\s*+(?=\S)(?:(?:#{marker}|"#{marker}")(?:(?=(#{ending}))|(?=\|(#{@name})=)))?/
    |> Regex.scan(text, capture: :all)
    |> Enum.any?(fn
      [_open] -> true
      [_closed, _ending] -> false
      [_closed, "", name] -> name not in names
    end)
  rescue
    # A text that is too large for the pattern was not checked.
    SystemLimitError -> true
  end
end
