defmodule ServiceRadar.Logging.ExactJson do
  @moduledoc """
  Reads and writes a JSON document without changing its numbers.

  A redaction decodes a document and encodes it again. Read as a float, a number
  with many digits would lose some of them, so fractions are decoded as `Decimal`
  and written back with the same digits, as numbers.
  """

  @spec decode(String.t()) :: {:ok, term()} | {:error, Jason.DecodeError.t()}
  def decode(text), do: Jason.decode(text, floats: :decimals)

  @spec encode!(term()) :: String.t()
  def encode!(value), do: value |> prepare() |> Jason.encode!()

  defp prepare(%Decimal{} = number), do: number |> Decimal.to_string() |> Jason.Fragment.new()
  defp prepare(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, prepare(v)} end)
  defp prepare(value) when is_list(value), do: Enum.map(value, &prepare/1)
  defp prepare(value), do: value
end
