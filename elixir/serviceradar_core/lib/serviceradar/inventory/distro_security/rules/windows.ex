defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Windows do
  @moduledoc """
  One full build per product, the one that contains the fix.

  Only the last number of a build counts updates. The numbers before it name the
  release, and builds of different releases say nothing about each other.
  """

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Numeric

  @impl true
  def affected(%{"fixed" => fixed}, installed, _package) do
    with {:ok, [major, minor, build, installed_update]} <- Numeric.parse(installed),
         {:ok, [^major, ^minor, ^build, fixed_update]} <- Numeric.parse(fixed) do
      if installed_update < fixed_update, do: {:affected, fixed}, else: {:fixed, fixed}
    else
      {:ok, _another_release} -> :no_statement
      {:error, _reason} -> :invalid_version
    end
  end
end
