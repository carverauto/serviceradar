defmodule ServiceRadar.Inventory.DistroSecurity.Rules.MacOS do
  @moduledoc "One macOS version per major version, the one that contains the fix."

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Numeric

  @impl true
  def affected(%{"fixed" => fixed}, installed, _package) do
    case Numeric.compare(installed, fixed) do
      {:ok, :lt} -> {:affected, fixed}
      {:ok, _at_or_above} -> {:fixed, fixed}
      {:error, _reason} -> :invalid_version
    end
  end
end
