defmodule ServiceRadar.Inventory.PackageVersions.Numeric do
  @moduledoc """
  Orders versions that are only numbers and dots, such as a Windows build
  (`10.0.26100.1234`) or a macOS version (`26.5`). A part that is missing counts
  as zero.
  """

  @type ordering :: :lt | :eq | :gt

  @spec compare(String.t() | nil, String.t()) :: {:ok, ordering()} | {:error, :invalid_version}
  def compare(left, right) do
    with {:ok, left} <- parse(left),
         {:ok, right} <- parse(right) do
      length = max(length(left), length(right))
      {:ok, order(pad(left, length), pad(right, length))}
    end
  end

  @doc "The numbers of a version."
  @spec parse(String.t() | nil) :: {:ok, [non_neg_integer(), ...]} | {:error, :invalid_version}
  def parse(version) when is_binary(version) do
    if Regex.match?(~r/\A\d+(?:\.\d+)*\z/, version),
      do: {:ok, version |> String.split(".") |> Enum.map(&String.to_integer/1)},
      else: {:error, :invalid_version}
  end

  def parse(_version), do: {:error, :invalid_version}

  defp pad(parts, length), do: parts ++ List.duplicate(0, length - length(parts))

  defp order(same, same), do: :eq
  defp order(left, right) when left < right, do: :lt
  defp order(_left, _right), do: :gt
end
