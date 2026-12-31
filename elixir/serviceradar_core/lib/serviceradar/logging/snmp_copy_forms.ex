defmodule ServiceRadar.Logging.SnmpCopyForms do
  @moduledoc """
  The forms in which a copy of a trap's text shows the community.

  `ServiceRadar.Logging.SnmpTrapCopies` knows a text and where it holds a community. A
  copy of it can differ in two ways:

    * ServiceRadar cut it, as a title, a text in a grouped notification or a
      deduplication key, possibly inside of the community;
    * the community of another trap is a part of this one, as `blue` is of `blue team`,
      and its copies were redacted first. A marker then stands in place of each such part.

  A letter or digit directly beside a copy, or beside such a part, makes it another word. Both
  follow this one rule: what `blue` leaves of `blue-team` has to count as a rest of it.
  """

  alias ServiceRadar.Logging.SecretRedaction
  alias ServiceRadar.Logging.SnmpSerializedJson
  alias ServiceRadar.Logging.SnmpSerializedTrap
  alias ServiceRadar.Logging.TextMask
  alias ServiceRadar.Notifications.Grouping

  @typedoc """
  A text as the words in front of each community, each community, and the words behind the
  last one; and the words that identify a copy that was cut behind them, if any do.
  """
  @type t :: {[{String.t(), String.t()}, ...], String.t(), cut_words() | nil}

  # The words, and how much of the text's words a copy shows when it shows them.
  @typep cut_words :: {String.t(), non_neg_integer()}

  # What `EventTitle` and `Notifications.Dedupe` put behind a text that they cut.
  @cut_mark ~r/\.\.\.|#[0-9a-f]{16}/
  @cut_mark_bytes 17
  # How many places in front of a marker are tried as the beginning of a community.
  @starts 3
  # A line of a grouped notification that was cut keeps more than this, also when a marker
  # stands in place of a part of it.
  @cut_line_bytes 500

  @doc "Divides `text` at the `ranges` of its communities."
  @spec new(String.t(), [TextMask.range(), ...], boolean()) :: t()
  def new(text, ranges, cut?) do
    {parts, done} =
      ranges
      |> TextMask.merge()
      |> Enum.map_reduce(0, fn {at, size}, done ->
        {{binary_part(text, done, at - done), binary_part(text, at, size)}, at + size}
      end)

    tail = from(text, done)
    {parts, tail, if(cut?, do: cut_words(parts, tail))}
  end

  # The words in front of the first community identify a cut copy, also where the cut is
  # inside of them. Behind a community that comes first, three words have to be left.
  defp cut_words([{words, _community} | parts], tail) do
    if String.trim(words) == "" do
      # The words can stand on both sides of a further community.
      {shown, size, missing} =
        Enum.reduce(Enum.map(parts, &elem(&1, 0)) ++ [tail], {[], byte_size(words), 3}, fn
          _words, {shown, size, 0} ->
            {shown, size, 0}

          words, {shown, size, missing} ->
            own = first_words(words, missing)
            missing = missing - length(String.split(own))
            # The next ones stand behind all of these.
            size = size + if(missing == 0, do: byte_size(own), else: byte_size(words))
            {[String.trim(own) | shown], size, missing}
        end)

      if missing == 0, do: {Enum.max_by(shown, &byte_size/1), size}
    else
      {words, 0}
    end
  end

  defp first_words(text, count) do
    case Regex.run(~r/\A(?:\s*\S+){1,#{count}}/, text) do
      [words] -> words
      nil -> ""
    end
  end

  @doc "Whether `kept`, the text up to a cut, holds the words that identify a cut copy."
  @spec cut_copy?(t(), String.t()) :: boolean()
  def cut_copy?({_parts, _tail, nil}, _kept), do: false

  def cut_copy?({parts, tail, {_words, needed}}, kept) do
    {shown, left} =
      Enum.reduce(parts, {0, byte_size(kept)}, fn {words, community}, {shown, left} ->
        {shown + min(byte_size(words), left),
         max(left - byte_size(words) - byte_size(community), 0)}
      end)

    shown + min(byte_size(tail), left) >= needed
  end

  @doc "The text without its communities."
  @spec redacted(t()) :: String.t()
  def redacted({parts, tail, _cut_words}) do
    marker = SecretRedaction.redacted()
    IO.iodata_to_binary([Enum.map(parts, fn {words, _community} -> [words, marker] end), tail])
  end

  @doc "The whole text."
  @spec text(t()) :: String.t()
  def text({parts, tail, _cut_words}),
    do: IO.iodata_to_binary([Enum.map(parts, &Tuple.to_list/1), tail])

  @doc "How many words the text has beside its communities."
  @spec words(t()) :: non_neg_integer()
  def words(form), do: form |> redacted() |> count_words()

  @doc "How many words a redacted text has beside its markers."
  @spec count_words(String.t()) :: non_neg_integer()
  def count_words(redacted),
    do: redacted |> String.replace(SecretRedaction.redacted(), " ") |> String.split() |> length()

  @doc "Masks copies in stored text, an alert projection or an active rendered input."
  @spec redact_text(String.t(), [t()], [{String.t(), String.t()}], :all | :alert | :traps) ::
          String.t()
  def redact_text(value, forms, pairs, :alert) do
    # Match every group against the original display value. Replacing a
    # shorter phrase first could hide the rest of an overlapping copy.
    known = Enum.flat_map(forms, &copy_ranges(value, &1, form_kind(&1), :alert, false))
    exact = Enum.flat_map(pairs, &alert_matches(value, &1))
    TextMask.mask(value, known ++ exact, SecretRedaction.redacted())
  end

  def redact_text(value, forms, pairs, scope) do
    value = Enum.reduce(forms, value, &redact(&2, &1, scope))

    Enum.reduce(pairs, value, fn {form, redacted}, value ->
      redact_pair(value, form, redacted, scope)
    end)
  end

  # A text of one or two words can be a part of what an operator entered.
  defp unrestricted?(form), do: words(form) > 2 or SnmpSerializedTrap.serialized_form?(text(form))

  defp redact(value, form, scope) do
    short? = scope == :traps and not unrestricted?(form)
    ranges = copy_ranges(value, form, form_kind(form), scope, short?)
    TextMask.mask(value, ranges, SecretRedaction.redacted())
  end

  defp alert_matches(_value, {form, redacted}) when form in ["", redacted], do: []

  defp alert_matches(value, {form, redacted}) do
    ranges = alert_pair_ranges(form, redacted)
    kind = SnmpSerializedTrap.form_kind(form, ranges)
    copy_ranges(value, {:exact, form, ranges}, kind, :alert, false)
  end

  defp redact_pair(value, form, redacted, scope) do
    ranges = SnmpSerializedJson.relative_mask_ranges(form, redacted)

    cond do
      ranges != [] and TextMask.mask(form, ranges, SecretRedaction.redacted()) == redacted ->
        redact(value, new(form, ranges, false), scope)

      scope == :all or count_words(redacted) > 2 or
        SnmpSerializedTrap.serialized_form?(form) or String.trim(value) == form ->
        redact_raw_pair(value, form, redacted)

      true ->
        value
    end
  end

  defp alert_pair_ranges(form, redacted) do
    marker = SecretRedaction.redacted()

    exact_ranges(form, redacted, marker) ||
      after_marker(form, redacted, marker) ||
      exact_ranges(form, collapse_markers(redacted, marker), marker) ||
      [{0, byte_size(form)}]
  end

  # A previously masked prefix can end immediately before the new mask.
  # Only the alert projection has evidence of that whole original phrase.
  defp after_marker(form, redacted, marker) do
    prefix = :binary.longest_common_prefix([form, redacted])

    with true <- prefix >= byte_size(marker),
         true <- String.ends_with?(binary_part(form, 0, prefix), marker),
         [_ | _] = ranges <- exact_ranges(from(form, prefix), from(redacted, prefix), marker) do
      for {at, size} <- ranges, do: {prefix + at, size}
    else
      _ -> nil
    end
  end

  defp exact_ranges(form, redacted, marker) do
    ranges = SnmpSerializedJson.relative_mask_ranges(form, redacted)

    if ranges != [] and TextMask.mask(form, ranges, marker) == redacted,
      do: ranges
  end

  defp collapse_markers(text, marker) do
    double = marker <> marker

    if String.contains?(text, double),
      do: text |> String.replace(double, marker) |> collapse_markers(marker),
      else: text
  end

  defp redact_raw_pair(value, form, redacted) do
    raw = TextMask.whole_words(value, [form], &TextMask.apart?/2)

    ranges =
      if :binary.match(value, ["[", "{"]) == :nomatch,
        do: raw,
        else: SnmpSerializedTrap.outside_docs(value, raw)

    TextMask.mask(value, ranges, redacted)
  end

  defp copy_ranges(value, form, kind, scope, short?) do
    allow_raw? = not short? or String.trim(value) == text(form)

    if :binary.match(value, ["[", "{"]) == :nomatch do
      if allow_raw?, do: matches(value, form), else: []
    else
      found = matches(value, form)

      if found == [] and not String.contains?(value, "\\") do
        []
      else
        raw = if allow_raw?, do: found, else: []

        SnmpSerializedTrap.scoped_copy_ranges(
          value,
          raw,
          kind,
          purpose(value, form, kind, scope),
          &copy_ranges(&1, form, kind, scope, short?)
        )
      end
    end
  end

  defp purpose(_value, _form, _kind, :all), do: :stored
  defp purpose(_value, _form, _kind, :alert), do: :alert

  # A complete body matched its own trap attributes. A phrase within an
  # action still needs the stricter checks on each destination field.
  defp purpose(value, form, :rendered_json, :traps) do
    if String.trim(value) == text(form), do: :body, else: :copy
  end

  defp purpose(_value, _form, _kind, :traps), do: :copy

  defp form_kind({parts, _tail, _cut_words} = form) do
    {ranges, _pos} =
      Enum.map_reduce(parts, 0, fn {words, community}, pos ->
        at = pos + byte_size(words)
        size = byte_size(community)
        {{at, size}, at + size}
      end)

    SnmpSerializedTrap.form_kind(text(form), ranges)
  end

  defp matches(value, {:exact, text, ranges}) do
    for {offset, _} <- TextMask.whole_words(value, [text], &TextMask.apart?/2),
        {at, size} <- ranges,
        do: {offset + at, size}
  end

  defp matches(value, {[{words, community} | _] = parts, tail, cut_words}) do
    # How much of the text's words have to stand in front of a cut.
    left = if cut_words, do: elem(cut_words, 1)

    for at <- starts(value, words, community),
        TextMask.starts_apart?(value, at),
        range <- match(value, at, at, parts, tail, left) || [],
        do: range
  end

  defp starts(value, "", community) do
    marker = SecretRedaction.redacted()

    # What stands between two markers is read once, and a copy begins at one of the longest
    # matches in front of a marker, so a sender cannot make this slow.
    {in_part, _end} =
      value
      |> :binary.matches(marker)
      |> Enum.map_reduce(0, fn {at, size}, from ->
        starts =
          min(at - from, byte_size(community) - 1)..0//-1
          |> Stream.filter(fn length ->
            binary_part(value, at - length, length) == binary_part(community, 0, length) and
              TextMask.starts_apart?(value, at - length)
          end)
          |> Stream.map(&(at - &1))
          |> Enum.take(@starts)

        {starts, at + size}
      end)

    Enum.uniq(TextMask.places(value, community) ++ List.flatten(in_part))
  end

  defp starts(value, words, _community), do: TextMask.places(value, words)

  # The ranges of the communities in the copy that begins at `start` and was read up to `at`,
  # or `nil` when it is no copy. A cut counts behind `left` more of the words, and never when
  # that is `nil`.
  defp match(value, start, at, [{words, community} | parts], tail, left) do
    if String.starts_with?(from(value, at), words) do
      at = at + byte_size(words)
      left = left && left - byte_size(words)

      match_community(value, start, at, community, parts, tail, left) ||
        if(left && left <= 0, do: cut_community(value, at, community))
    else
      cut_in_words(value, at, words, left)
    end
  end

  defp match(value, start, at, [], tail, left) do
    whole? =
      String.starts_with?(from(value, at), tail) and
        TextMask.apart?(value, {start, at + byte_size(tail) - start})

    if whole?, do: [], else: cut_in_words(value, at, tail, left)
  end

  defp match_community(value, start, at, community, parts, tail, left) do
    marker = SecretRedaction.redacted()
    redacted = if String.starts_with?(from(value, at), marker), do: [byte_size(marker)], else: []

    Enum.find_value(whole_lengths(value, at, community) ++ redacted, fn size ->
      others = match(value, start, at + size, parts, tail, left)
      others && [{at, size} | others]
    end)
  end

  defp cut_community(value, at, community) do
    case Enum.max(cut_lengths(value, at, community), fn -> nil end) do
      nil -> nil
      0 -> []
      length -> [{at, length}]
    end
  end

  # What stands in front of the cut is the text, and nothing of a community follows.
  defp cut_in_words(_value, _at, _words, nil), do: nil

  defp cut_in_words(value, at, words, left) do
    length = cut_length(value, at, words)
    if length && length >= left, do: []
  end

  @doc "How long the text at `at` can be that shows all of `community`, or its rest beside a marker."
  @spec whole_lengths(String.t(), non_neg_integer(), String.t()) :: [pos_integer()]
  def whole_lengths(value, at, community) do
    whole =
      if String.starts_with?(from(value, at), community), do: [byte_size(community)], else: []

    whole ++
      in_part(value, at, community, fn {before, _start, behind, shown?} ->
        # The rest ends with the community.
        for length <- min(byte_size(behind), byte_size(community) - before - 1)..0//-1,
            left = binary_part(behind, 0, length),
            String.ends_with?(community, left),
            shown? or String.trim(left) != "",
            TextMask.apart?(community, {before, byte_size(community) - length - before}),
            do: length
      end)
  end

  @doc """
  How long the text at `at` can be that shows the beginning of `community` in front of a
  cut, or the beginning of its rest behind a marker. 0 when the cut is in front of it.
  """
  @spec cut_lengths(String.t(), non_neg_integer(), String.t()) :: [non_neg_integer()]
  def cut_lengths(value, at, community) do
    List.wrap(cut_length(value, at, community)) ++
      in_part(value, at, community, fn {before, start, behind, shown?} ->
        for length <- cuts(value, start, behind),
            left = binary_part(behind, 0, length),
            if(String.trim(left) == "",
              do: shown?,
              else: rest_at(community, before, before + 1, left) != nil
            ),
            do: length
      end)
  end

  # Calls `lengths` for each marker that can stand in place of a part of the community, with
  # how much of the community is in front of that part, where the text behind the marker starts,
  # this text up to the next marker, and whether any other part of the community is shown.
  defp in_part(value, at, community, lengths) do
    marker = SecretRedaction.redacted()
    scope = {at, min(byte_size(value) - at, byte_size(community) + byte_size(marker))}

    with {found, size} <- :binary.match(value, marker, scope: scope),
         before when before < byte_size(community) <- found - at,
         shown = binary_part(value, at, before),
         true <- shown == binary_part(community, 0, before) do
      for {_before, start, _behind, _shown?} = place <-
            markers(value, found + size, community, before, String.trim(shown) != ""),
          length <- lengths.(place),
          do: start + length - at
    else
      _whole -> []
    end
  end

  # The text between two markers is a part of the community as well.
  defp markers(value, start, community, before, shown?) do
    marker = SecretRedaction.redacted()
    [behind | more] = value |> from(start) |> :binary.split(marker)
    place = {before, start, behind, shown?}

    with [_ | _] <- more,
         true <- behind != "",
         found when found != nil <- rest_at(community, before, before + 1, behind),
         next = found + byte_size(behind),
         true <- next < byte_size(community) and TextMask.starts_apart?(community, next) do
      start = start + byte_size(behind) + byte_size(marker)
      [place | markers(value, start, community, next, shown? or String.trim(behind) != "")]
    else
      _last -> [place]
    end
  end

  # The marker changed the length of a text in a grouped notification, so its end can be a cut.
  defp cuts(value, start, behind) do
    mark = for [{mark, _size}] <- [Regex.run(@cut_mark, behind, return: :index)], do: mark

    case :binary.match(behind, "\n") do
      {line, _size} -> [line | mark]
      :nomatch when start + byte_size(behind) == byte_size(value) -> [byte_size(behind) | mark]
      :nomatch -> mark
    end
  end

  # Where `left` stands in the community behind one or more whole words that begin at `before`.
  defp rest_at(community, before, from, left) do
    case :binary.match(community, left, scope: {from, byte_size(community) - from}) do
      {at, _size} ->
        if TextMask.apart?(community, {before, at - before}),
          do: at,
          else: rest_at(community, before, at + 1, left)

      :nomatch ->
        nil
    end
  end

  # How much of `form` stands at `at` in front of a cut, or `nil` when nothing was cut there.
  defp cut_length(value, at, form) do
    rest = from(value, at)
    same = :binary.longest_common_prefix([rest, form])
    window = binary_part(rest, 0, min(byte_size(rest), same + @cut_mark_bytes))

    marks = for [{mark, _size}] <- Regex.scan(@cut_mark, window, return: :index), do: mark

    # What follows a cut in a grouped notification can begin like the rest of the text.
    members =
      for length <- same..max(same - 3, 0)//-1,
          Grouping.cut_member_text?(binary_part(value, 0, at + length)),
          do: length

    marked = if cut_marked_line?(value, at + same), do: [same], else: []
    (marks ++ members ++ marked) |> Enum.filter(&(&1 <= same)) |> Enum.max(fn -> nil end)
  end

  # A marker changed the length of a text in a grouped notification, which tells no more where
  # it was cut. Such a line is long, and ends in the middle of the text.
  defp cut_marked_line?(value, stop) do
    if stop == byte_size(value) or binary_part(value, stop, 1) == "\n" do
      start = line_start(value, stop)
      line = binary_part(value, start, stop - start)
      byte_size(line) > @cut_line_bytes and String.contains?(line, SecretRedaction.redacted())
    else
      false
    end
  end

  # Reads only the line, because a text can have a copy on each of many lines.
  defp line_start(_value, 0), do: 0

  defp line_start(value, at),
    do: if(:binary.at(value, at - 1) == ?\n, do: at, else: line_start(value, at - 1))

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)
end
