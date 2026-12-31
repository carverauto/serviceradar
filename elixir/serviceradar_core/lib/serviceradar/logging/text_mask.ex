defmodule ServiceRadar.Logging.TextMask do
  @moduledoc """
  Finds whole words in a text and replaces ranges of it.

  A pattern would be simpler, but its size is limited and an SNMP community is
  not: a sender chooses it.
  """

  @type range :: {non_neg_integer(), pos_integer()}

  @doc "Where one of `texts` is a whole word, or what else `counts?` accepts."
  @spec whole_words(String.t(), [String.t()], (String.t(), range() -> boolean())) :: [range()]
  def whole_words(text, texts, counts? \\ &whole_word?/2) do
    for wanted <- texts,
        at <- places(text, wanted),
        range = {at, byte_size(wanted)},
        counts?.(text, range),
        do: range
  end

  @doc "Every place where `wanted` stands in `text`, also inside of another such place."
  @spec places(String.t(), String.t()) :: [non_neg_integer()]
  def places(text, wanted) do
    for {found, size} <- :binary.matches(text, wanted),
        at <- found..min(found + size - 1, byte_size(text) - size)//1,
        at == found or binary_part(text, at, size) == wanted,
        do: at
  end

  @doc "Where `pattern` matches with no letter or digit directly in front."
  @spec apart_matches(String.t(), Regex.t(), non_neg_integer()) :: [range()]
  def apart_matches(text, pattern, from \\ 0) do
    case Regex.run(pattern, text, return: :index, offset: from) do
      [{at, size} | _groups] ->
        if starts_apart?(text, at),
          do: [{at, size} | apart_matches(text, pattern, at + size)],
          else: apart_matches(text, pattern, at + 1)

      nil ->
        []
    end
  end

  @doc "Whether `range` is no part of a longer word, name or dotted number."
  @spec whole_word?(String.t(), range()) :: boolean()
  def whole_word?(text, {at, size}) do
    next = at + size

    starts_word?(text, at) and not word?(behind(text, next)) and
      not (behind(text, next) == "." and letter_or_digit?(behind(text, next + 1)))
  end

  @doc "Whether what begins at `at` does not continue a word, name or dotted number."
  @spec starts_word?(String.t(), non_neg_integer()) :: boolean()
  def starts_word?(text, at) do
    not word?(before(text, at)) and
      not (before(text, at) == "." and letter_or_digit?(before(text, at - 1)))
  end

  @doc """
  Whether no letter or digit stands directly beside `range`. A template can join a text to
  others with any other character.
  """
  @spec apart?(String.t(), range()) :: boolean()
  def apart?(text, {at, size}),
    do: starts_apart?(text, at) and not letter_or_digit?(behind(text, at + size))

  @doc "Whether no letter or digit stands directly in front of `at`."
  @spec starts_apart?(String.t(), non_neg_integer()) :: boolean()
  def starts_apart?(text, at), do: not letter_or_digit?(before(text, at))

  @doc "Replaces each range, and ranges that overlap as one."
  @spec mask(String.t(), [range()], String.t()) :: String.t()
  def mask(text, ranges, replacement) do
    {masked, done} =
      ranges
      |> merge()
      |> Enum.reduce({[], 0}, fn {at, size}, {masked, done} ->
        {[masked, binary_part(text, done, at - done), replacement], at + size}
      end)

    IO.iodata_to_binary([masked, binary_part(text, done, byte_size(text) - done)])
  end

  @doc "The ranges in the order of the text, with those that overlap as one."
  @spec merge([range()]) :: [range()]
  def merge(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {at, size}, [{from, length} | merged] when at < from + length ->
        [{from, max(length, at + size - from)} | merged]

      range, merged ->
        [range | merged]
    end)
    |> Enum.reverse()
  end

  @doc "Finds byte ranges in `orig` that `mask/3` replaces with `marker` to produce `clean`."
  @spec relative_ranges(String.t(), String.t(), String.t()) :: [range()]
  def relative_ranges(orig, clean, marker) do
    case split_clean(orig, clean, marker) do
      {:ok, start, stop, pieces} -> match_left(orig, start, stop, pieces, marker, [])
      :error -> []
    end
  end

  @doc "Unique byte ranges in `orig` that `mask/3` replaces with `marker` to produce `clean`."
  @spec unique_ranges(String.t(), String.t(), String.t()) :: {:ok, [range()]} | :error
  def unique_ranges(orig, clean, marker) do
    with {:ok, start, stop, pieces} <- split_clean(orig, clean, marker),
         [_ | _] = left <- match_left(orig, start, stop, pieces, marker, []),
         true <- mask(orig, left, marker) == clean,
         ^left <- match_right(orig, start, stop, Enum.reverse(pieces), marker, []) do
      {:ok, left}
    else
      _ -> :error
    end
  end

  defp split_clean(orig, clean, marker)
       when is_binary(orig) and is_binary(clean) and is_binary(marker) and marker != "" do
    case String.split(clean, marker) do
      [_unchanged] ->
        :error

      [first | rest] ->
        if String.starts_with?(orig, first) do
          {start, rest} = strip_leading(orig, byte_size(first), rest, marker)
          {pieces, [last]} = Enum.split(rest, -1)
          stop = byte_size(orig) - byte_size(last)

          if stop > start and String.ends_with?(orig, last) do
            {stop, pieces} = strip_trailing(orig, start, stop, Enum.reverse(pieces), marker)
            {:ok, start, stop, pieces}
          else
            :error
          end
        else
          :error
        end
    end
  end

  defp split_clean(_orig, _clean, _marker), do: :error

  defp strip_leading(orig, start, [piece | [_ | _] = rest], marker) do
    chunk = marker <> piece
    len = byte_size(chunk)

    if start + len < byte_size(orig) and binary_part(orig, start, len) == chunk,
      do: strip_leading(orig, start + len, rest, marker),
      else: {start, [piece | rest]}
  end

  defp strip_leading(_orig, start, rest, _marker), do: {start, rest}

  defp strip_trailing(orig, start, stop, [piece | rest], marker) do
    chunk = piece <> marker
    len = byte_size(chunk)

    if stop - len > start and binary_part(orig, stop - len, len) == chunk,
      do: strip_trailing(orig, start, stop - len, rest, marker),
      else: {stop, Enum.reverse([piece | rest])}
  end

  defp strip_trailing(_orig, _start, stop, [], _marker), do: {stop, []}

  defp match_left(orig, pos, stop, [], marker, acc) do
    if stop > pos, do: Enum.reverse(maybe_add_range(orig, pos, stop - pos, marker, acc)), else: []
  end

  defp match_left(orig, pos, stop, ["" | rest], marker, acc) do
    case first_match(orig, marker, pos + 1, stop) do
      nil ->
        []

      found ->
        match_left(
          orig,
          found,
          stop,
          rest,
          marker,
          maybe_add_range(orig, pos, found - pos, marker, acc)
        )
    end
  end

  defp match_left(orig, pos, stop, [piece | rest], marker, acc) do
    case first_match(orig, piece, pos + 1, stop - 1) do
      nil ->
        []

      found ->
        match_left(
          orig,
          found + byte_size(piece),
          stop,
          rest,
          marker,
          maybe_add_range(orig, pos, found - pos, marker, acc)
        )
    end
  end

  defp match_right(orig, start, stop, [], marker, acc) do
    if stop > start, do: maybe_add_range(orig, start, stop - start, marker, acc), else: []
  end

  defp match_right(orig, start, stop, ["" | rest], marker, acc) do
    case last_match(orig, marker, start + 1, stop) do
      nil ->
        []

      found ->
        match_right(
          orig,
          start,
          found,
          rest,
          marker,
          maybe_add_range(orig, found, stop - found, marker, acc)
        )
    end
  end

  defp match_right(orig, start, stop, [piece | rest], marker, acc) do
    case last_match(orig, piece, start + 1, stop - 1) do
      nil ->
        []

      found ->
        after_piece = found + byte_size(piece)

        match_right(
          orig,
          start,
          found,
          rest,
          marker,
          maybe_add_range(orig, after_piece, stop - after_piece, marker, acc)
        )
    end
  end

  defp first_match(orig, piece, min_pos, max_end) when max_end - min_pos >= byte_size(piece) do
    case :binary.match(orig, piece, scope: {min_pos, max_end - min_pos}) do
      {found, _size} -> found
      :nomatch -> nil
    end
  end

  defp first_match(_orig, _piece, _min_pos, _max_end), do: nil

  defp last_match(orig, piece, min_pos, max_end) when max_end - min_pos >= byte_size(piece) do
    case :binary.matches(orig, piece, scope: {min_pos, max_end - min_pos}) do
      [] ->
        nil

      matches ->
        {found, size} = List.last(matches)
        top = min(found + size - 1, max_end - size)

        Enum.find(top..found//-1, fn at ->
          at == found or binary_part(orig, at, size) == piece
        end)
    end
  end

  defp last_match(_orig, _piece, _min_pos, _max_end), do: nil

  defp maybe_add_range(orig, pos, len, marker, acc) do
    if binary_part(orig, pos, len) == marker, do: acc, else: [{pos, len} | acc]
  end

  # The character in front of a place and the one at it, or `nil` at the ends of the text.
  defp before(text, at) do
    Enum.find_value(1..4//1, fn size ->
      if size <= at do
        case binary_part(text, at - size, size) do
          <<_character::utf8>> = character -> character
          _part -> nil
        end
      end
    end)
  end

  defp behind(text, at) when at < byte_size(text) do
    case binary_part(text, at, byte_size(text) - at) do
      <<character::utf8, _rest::binary>> -> <<character::utf8>>
      _no_character -> nil
    end
  end

  defp behind(_text, _end), do: nil

  defp word?(character), do: character in ["_", "-"] or letter_or_digit?(character)

  defp letter_or_digit?(nil), do: false

  defp letter_or_digit?(<<byte>>), do: byte in ?0..?9 or byte in ?A..?Z or byte in ?a..?z

  # A script that puts no space between its words does not show where one ends.
  defp letter_or_digit?(character) do
    character =~
      ~r/\A(?![\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Thai}\p{Lao}\p{Khmer}\p{Myanmar}])[\p{L}\p{M}\p{N}]/u
  end
end
