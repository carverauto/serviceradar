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
