defmodule ServiceRadar.Analytics.StarRocks.Literal do
  @moduledoc """
  Renders values as StarRocks SQL literals.

  The Frontend is queried over the text protocol, which has no bind parameters,
  so a value reaches it as part of the statement.
  """

  @doc """
  A StarRocks string literal. Backslash is the escape character in StarRocks
  (MySQL) string literals, so it is escaped before the quote.
  """
  @spec string(String.t()) :: String.t()
  def string(value) when is_binary(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("'", "\\'")

    "'" <> escaped <> "'"
  end

  @doc """
  The literal for a plain IPv4 or IPv6 address, or `:error` for anything else.

  The address is rendered as given, because the column holds it as it was
  written and equality has to meet it in that form. `:inet` ignores the text of
  an IPv6 zone, so the characters are checked as well as the parse: a value
  with a zone or surrounding whitespace is refused, never shortened to the
  address inside it.
  """
  @spec address(term()) :: {:ok, String.t()} | :error
  def address(value) when is_binary(value) do
    with true <- value =~ ~r/\A[0-9A-Fa-f:.]+\z/,
         {:ok, _parsed} <- value |> String.to_charlist() |> :inet.parse_strict_address() do
      {:ok, string(value)}
    else
      _ -> :error
    end
  end

  def address(_value), do: :error
end
