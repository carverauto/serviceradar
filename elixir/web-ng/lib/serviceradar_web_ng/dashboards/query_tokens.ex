defmodule ServiceRadarWebNG.Dashboards.QueryTokens do
  @moduledoc """
  Splits an SRQL query into its tokens, and sets its time range or adds filters.

  Follows the SRQL parser: whitespace inside quotes, parentheses or brackets
  does not end a token. Like the parser it reads code points, since a quote and
  a combining mark after it are one grapheme.
  """

  @quotes ["\"", "'", "`"]

  @spec split(String.t()) :: [String.t()]
  def split(query), do: query |> String.codepoints() |> split("", nil, 0, [])

  defp split([], token, _quote, _depth, tokens), do: token |> finish(tokens) |> Enum.reverse()

  defp split(["\\", next | rest], token, quote, depth, tokens) when not is_nil(quote) do
    split(rest, token <> "\\" <> next, quote, depth, tokens)
  end

  defp split([quote | rest], token, quote, depth, tokens), do: split(rest, token <> quote, nil, depth, tokens)

  defp split([char | rest], token, nil, depth, tokens) when char in @quotes do
    split(rest, token <> char, char, depth, tokens)
  end

  defp split([char | rest], token, nil, depth, tokens) when char in ["(", "["] do
    split(rest, token <> char, nil, depth + 1, tokens)
  end

  defp split([char | rest], token, nil, depth, tokens) when char in [")", "]"] do
    split(rest, token <> char, nil, max(depth - 1, 0), tokens)
  end

  defp split([char | rest], token, nil, 0, tokens) do
    if String.trim(char) == "" do
      split(rest, "", nil, 0, finish(token, tokens))
    else
      split(rest, token <> char, nil, 0, tokens)
    end
  end

  defp split([char | rest], token, quote, depth, tokens), do: split(rest, token <> char, quote, depth, tokens)

  defp finish("", tokens), do: tokens
  defp finish(token, tokens), do: [token | tokens]

  @doc "The lower-case key of a `key:value` token, or nil for a token without a colon."
  @spec key(String.t()) :: String.t() | nil
  def key(token) do
    case String.split(token, ":", parts: 2) do
      [key, _value] -> String.downcase(key)
      [_word] -> nil
    end
  end

  @doc "The time ranges a client may put in place of a query's own."
  @spec time_ranges() :: [String.t()]
  def time_ranges, do: ~w(last_1h last_6h last_24h last_7d last_30d)

  @doc "Replaces the query's own time range with `range`, or adds it when there is none."
  @spec put_time(String.t(), String.t()) :: String.t()
  def put_time(query, range) do
    tokens = split(query)

    tokens
    |> Enum.zip(["" | tokens])
    |> Enum.reject(fn {token, previous} -> time_range?(token, previous) end)
    |> Enum.map(&elem(&1, 0))
    |> Kernel.++(["time:" <> range])
    |> Enum.join(" ")
  end

  @doc "Whether the query limits the time of its rows by itself."
  @spec timed?(String.t()) :: boolean()
  def timed?(query) do
    tokens = split(query)

    tokens
    |> Enum.zip(["" | tokens])
    |> Enum.any?(fn {token, previous} ->
      time_range?(token, previous) or key(token) in ["first_seen", "first_seen_time"]
    end)
  end

  @doc """
  Adds `field:value` tokens. They follow the `in:` token, because what stands
  after a `stats:` clause can belong to it.
  """
  @spec put_filters(String.t(), [String.t()]) :: String.t()
  def put_filters(query, []), do: query

  def put_filters(query, filters) do
    {before, rest} = query |> split() |> Enum.split_while(&(key(&1) != "in"))
    {entity, rest} = Enum.split(rest, 1)
    Enum.join(before ++ entity ++ filters ++ rest, " ")
  end

  # In `stats:count() as n by time:5m` the time is a bucket size, not a range.
  defp time_range?(token, previous) do
    key(token) in ["time", "timeframe"] and String.downcase(previous) != "by"
  end
end
