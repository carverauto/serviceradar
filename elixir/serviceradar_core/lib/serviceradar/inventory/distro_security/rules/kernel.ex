defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Kernel do
  @moduledoc """
  Decides for a kernel that no distribution built.

  An entry has `"ranges"`, one for each line of kernel releases that was
  maintained when the problem was fixed: vulnerable from `"introduced"` (from
  the first release when it is missing) to `"fixed"`, or without end when that
  line has no fix yet.
  """

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Kernel

  @impl true
  def affected(%{"ranges" => ranges}, installed, _package) do
    outcomes = Enum.map(ranges, &outcome(&1, installed))

    cond do
      :invalid_version in outcomes -> :invalid_version
      outcome = Enum.find(outcomes, &match?({:affected, _fixed}, &1)) -> outcome
      true -> :not_affected
    end
  end

  def affected(_entry, _installed, _package), do: :invalid_version

  defp outcome(range, installed) do
    with {:ok, from} <- Kernel.compare(installed, range["introduced"] || "0"),
         {:ok, to} <- compare_end(installed, range["fixed"]) do
      if from != :lt and to == :lt, do: {:affected, range["fixed"]}, else: :not_affected
    else
      {:error, :invalid_version} -> :invalid_version
    end
  end

  defp compare_end(_installed, nil), do: {:ok, :lt}
  defp compare_end(installed, fixed), do: Kernel.compare(installed, fixed)
end
