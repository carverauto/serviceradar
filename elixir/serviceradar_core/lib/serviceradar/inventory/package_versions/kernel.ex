defmodule ServiceRadar.Inventory.PackageVersions.Kernel do
  @moduledoc """
  Compares releases of the Linux kernel as kernel.org numbers them.

  Text after the numbers, as in `6.6.30-custom`, is the name somebody gave to
  their own build. Only `-rc` is part of the number: `6.10-rc3` comes before
  `6.10`.
  """

  @release ~r/\A(\d+(?:\.\d+)*)(?:-rc(\d+))?/

  @spec compare(String.t(), String.t()) ::
          {:ok, :lt | :eq | :gt} | {:error, :invalid_version}
  def compare(left, right) do
    with {:ok, left} <- parse(left), {:ok, right} <- parse(right) do
      cond do
        left < right -> {:ok, :lt}
        left > right -> {:ok, :gt}
        true -> {:ok, :eq}
      end
    end
  end

  @doc "The release as a term that sorts in the order of releases."
  @spec parse(String.t() | nil) :: {:ok, tuple()} | {:error, :invalid_version}
  def parse(release) when is_binary(release) do
    case Regex.run(@release, release, capture: :all_but_first) do
      [numbers | candidate] -> {:ok, {numbers(numbers), candidate(candidate)}}
      nil -> {:error, :invalid_version}
    end
  end

  def parse(_release), do: {:error, :invalid_version}

  # 6.10 and 6.10.0 are the same release.
  defp numbers(text) do
    text
    |> String.split(".")
    |> Enum.map(&String.to_integer/1)
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == 0))
    |> Enum.reverse()
  end

  # Every number is smaller than any atom.
  defp candidate([number]), do: String.to_integer(number)
  defp candidate([]), do: :released
end
