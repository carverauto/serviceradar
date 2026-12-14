defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Deb do
  @moduledoc "One fixed version per release, or none when there is no fix yet."

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Debian

  @impl true
  def affected(%{"fixed" => fixed}, installed, _package) do
    case Debian.compare(installed, fixed) do
      {:ok, :lt} -> {:affected, fixed}
      {:ok, _at_or_above} -> {:fixed, fixed}
      {:error, _reason} -> :invalid_version
    end
  end

  def affected(_entry, _installed, _package), do: {:affected, nil}
end
