defmodule ServiceRadar.Logging.RefusedCommunity do
  @moduledoc """
  Redacts the community that a device reports as refused, behind the words `community name`
  or `community string`.

  The value stands on the line of these words, and ends in front of the next such words at the
  latest. Within that:

    * a value in quotes goes up to its closing quote, or up to the end when that is missing,
      because a title or a device can cut a text;
    * a value without quotes goes up to the next blank, or up to the double quote that ends the
      text around it, without the punctuation behind it.

  The text can be a part of a JSON document that was not decoded. A quote then has
  backslashes in front of it, and their number tells whether it closes the value, stands
  inside of it, or ends the text around it. A line break is written as `\\n` there. It
  cannot be told from a backslash in a value, so it ends a value only in front of the next
  words.
  """

  @label ~r/(?:(?<![A-Za-z0-9_])|(?<=\\[nrt]))community (?:name|string)(?:\h+or\h+user\h+name)?\h*[:=]\h*/i

  # What stands behind a string in a document.
  @blanks ~S/(?:\s|\\{1,7}[nrt])*+/
  @scalar ~S/(?:-?\d[\d.eE+-]*+|(?i:true|false|null|nil|none))/ <> @blanks <> ~S/(?:[,}\]]|\z)/
  @string_end Regex.compile!(
                ~S/\A/ <>
                  @blanks <>
                  "(?::|," <>
                  @blanks <>
                  ~S/(?:\\{0,7}["']|[\[{]|/ <>
                  @scalar <> ~S/|\z)|[}\]](?:[\s,}\]"'\\)]|\z)|\z)/
              )

  # A quote has 0, 1, 3, 7 ... backslashes in a text that was encoded 0, 1, 2, 3 ... times.
  @opening ~r/\A((?:\\{7}|\\{3}|\\)?)(["'])/
  @quote ~r/(?<!\\)(\\*+)(["'])/
  @first_quote ~r/\A(\\*+)(["'])/
  @bare ~r/\A\S++/

  @doc "Replaces each refused community in `text` by `marker`."
  @spec redact(String.t(), String.t()) :: String.t()
  def redact(text, marker) do
    labels = @label |> Regex.scan(text, return: :index) |> List.flatten()
    next = labels |> Enum.map(&elem(&1, 0)) |> Enum.drop(1)

    {parts, done, _open} =
      labels
      |> Enum.zip(next ++ [nil])
      |> Enum.reduce({[], 0, {[], false}}, fn {{at, size}, next}, {parts, done, open} ->
        from = at + size
        before = binary_part(text, done, from - done)
        open = open_quotes(text, before, done, open)
        {length, replacement} = text |> place(from, next) |> value(open, marker)
        {[parts, before, replacement], from + length, open}
      end)

    IO.iodata_to_binary([parts, binary_part(text, done, byte_size(text) - done)])
  end

  # The strings that are open behind `before`, which begins at `from`: how many backslashes the
  # double quotes of each have as its mark, the innermost first, and whether one in single quotes
  # is open in that. A label in no string stands in no document.
  defp open_quotes(text, before, from, open) do
    @quote
    |> Regex.scan(before, return: :index)
    |> Enum.reduce(open, fn [{at, size}, {_at, count}, {mark_at, 1}], {marks, single} ->
      begins = begins_string?(text, from + at)

      case :binary.at(before, mark_at) do
        ?" -> {toggle(marks, mark_size(count), begins), false}
        ?' when single -> {marks, letter_or_digit?(text, from + at + size)}
        ?' -> {marks, begins}
      end
    end)
  end

  defp toggle([mark | outer], size, begins) when mark > size, do: toggle(outer, size, begins)
  defp toggle([size | outer], size, _begins), do: outer
  defp toggle(marks, size, true), do: [size | marks]
  defp toggle(marks, _size, false), do: marks

  defp begins_string?(_text, 0), do: true
  defp begins_string?(text, at), do: :binary.at(text, at - 1) in ~c" \t\r\n[{(,:=\"'"

  defp letter_or_digit?(text, at) do
    at < byte_size(text) and
      (:binary.at(text, at) in ?a..?z or :binary.at(text, at) in ?A..?Z or
         :binary.at(text, at) in ?0..?9)
  end

  defp mark_size(count) when rem(count, 2) == 0, do: 0
  defp mark_size(count), do: 2 * mark_size(div(count - 1, 2)) + 1

  # Where the value behind a label can stand.
  defp place(text, from, next) do
    place = binary_part(text, from, (next || byte_size(text)) - from)

    case :binary.match(place, ["\n", "\r"]) do
      {line_end, _size} -> binary_part(place, 0, line_end)
      :nomatch when next == nil -> place
      :nomatch -> binary_part(place, 0, without_separator(place, byte_size(place)))
    end
  end

  # What separates a value from the next label belongs to neither.
  defp without_separator(_place, 0), do: 0

  defp without_separator(place, size) do
    case :binary.at(place, size - 1) do
      char when char in ~c" \t,;|" -> without_separator(place, size - 1)
      char when char in ~c"nrt" -> without_line_break(place, size)
      _other -> size
    end
  end

  defp without_line_break(place, size) do
    case without_backslashes(place, size - 1) do
      begin when begin < size - 1 -> without_separator(place, begin)
      _no_backslash -> size
    end
  end

  defp without_backslashes(place, size) do
    if size > 0 and :binary.at(place, size - 1) == ?\\,
      do: without_backslashes(place, size - 1),
      else: size
  end

  # How long the value at the beginning of `place` is, and what replaces it.
  defp value(place, open, marker) do
    opening = Regex.run(@opening, place)

    cond do
      nothing?(place, open) -> {0, ""}
      opening -> quoted(place, opening, open, marker)
      true -> bare(place, open, marker)
    end
  end

  # No value was reported when the text ends right here.
  defp nothing?(place, open) do
    case Regex.run(@first_quote, place, return: :index) do
      nil -> false
      quote -> ends_text(place, quote, open) == 0
    end
  end

  defp bare(place, open, marker) do
    with [word] <- Regex.run(@bare, place),
         size when size > 0 <- trimmed(word, text_end(place, byte_size(word), open)) do
      # A template can have changed the letters of a marker. A name can begin with one.
      redacted? = String.downcase(binary_part(word, 0, size)) == String.downcase(marker)
      if redacted?, do: {0, ""}, else: {size, marker}
    else
      _no_value -> {0, ""}
    end
  end

  # Where the string around a value ends within the first `size` bytes of its place, or `size`.
  defp text_end(_place, size, {[], false}), do: size

  defp text_end(place, size, open) do
    @quote
    |> Regex.scan(binary_part(place, 0, size), return: :index)
    |> Enum.find_value(size, fn quote -> ends_text(place, quote, open) end)
  end

  # Where the text ends, when `quote` ends the string around it. What is behind the quote tells
  # that too, because a text can have a single quote mark in front of the label.
  defp ends_text(place, [{at, size}, {at, count}, {mark_at, 1}], {marks, single}) do
    outer =
      case {:binary.at(place, mark_at), marks} do
        {?', _marks} -> if single, do: 0
        {?", [mark | _outer]} -> outer(encoded_role(2 * mark + 1, count, 0))
        {?", []} -> nil
      end

    behind = binary_part(place, at + size, byte_size(place) - at - size)
    if outer && string_end?(outer, behind), do: mark_at - outer
  end

  # An encoded string can be all that the string around it holds.
  defp string_end?(outer, behind) do
    Regex.match?(@string_end, behind) or (outer > 0 and Regex.match?(~r/\A\\{0,3}"/, behind))
  end

  defp outer({:ends_text, outer}), do: outer
  defp outer(_role), do: nil

  # The size of a word without the punctuation behind it.
  defp trimmed(_word, 0), do: 0

  defp trimmed(word, size) do
    case :binary.at(word, size - 1) do
      char when char in ~c",;.:!?)" -> trimmed(word, size - 1)
      ?" -> trimmed(word, without_backslashes(word, size - 1))
      _other -> size
    end
  end

  defp quoted(place, [opening, backslashes, mark], open, marker) do
    begins = byte_size(opening)

    ends =
      @quote
      |> Regex.scan(place, return: :index, offset: begins)
      |> Enum.find_value(byte_size(place), fn quote ->
        if mark == "'",
          do: single_quoted_end(place, quote, open),
          else: double_quoted_end(place, quote, byte_size(backslashes))
      end)

    if ends <= begins, do: {0, ""}, else: {ends, opening <> marker <> opening}
  end

  # The double quotes of the value itself have `own` backslashes.
  defp double_quoted_end(place, [{at, size}, {at, count}, {mark_at, 1}], own) do
    case :binary.at(place, mark_at) == ?" and encoded_role(own, count, 0) do
      :closes -> at + size
      {:ends_text, outer} -> mark_at - outer
      _inside -> nil
    end
  end

  # JSON does not escape a single quote, but the value itself can. An apostrophe closes no value.
  defp single_quoted_end(place, [{at, size}, {at, count}, {mark_at, 1}] = quote, open) do
    closes =
      count == 0 and :binary.at(place, mark_at) == ?' and
        not letter_or_digit?(place, mark_at + 1)

    if closes, do: at + size, else: ends_text(place, quote, open)
  end

  # Decodes the text around the value, layer by layer. An even number of backslashes escapes
  # nothing, so the quote ends the string of that layer, which has `outer` of its own.
  defp encoded_role(0, count, _outer) when rem(count, 2) == 0, do: :closes
  defp encoded_role(0, _count, _outer), do: :inside
  defp encoded_role(_own, count, outer) when rem(count, 2) == 0, do: {:ends_text, outer}

  defp encoded_role(own, count, outer),
    do: encoded_role(div(own - 1, 2), div(count - 1, 2), 2 * outer + 1)
end
