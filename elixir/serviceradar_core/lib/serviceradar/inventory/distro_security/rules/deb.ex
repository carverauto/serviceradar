defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Deb do
  @moduledoc "One fixed version per release, or none when there is no fix yet."

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.PackageVersions.Debian

  # Debian lists a CVE in a package that contains the code but marks it
  # "unimportant" when it is no security issue there, for example because the
  # code is not built or the CVE is disputed. Debian itself does not count it
  # as a vulnerability, so neither does a host with the package.
  @impl true
  def affected(%{"rating" => "unimportant"}, _installed, _package), do: :not_affected

  def affected(%{"fixed" => fixed}, installed, _package) do
    case Debian.compare(installed, fixed) do
      {:ok, :lt} -> {:affected, fixed}
      {:ok, _at_or_above} -> {:fixed, fixed}
      {:error, _reason} -> :invalid_version
    end
  end

  def affected(_entry, _installed, _package), do: {:affected, nil}
end
