defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Kernel do
  @moduledoc """
  Decides for a kernel that no distribution built.

  An entry has `"ranges"`, one for each line of kernel releases that was
  maintained when the problem was fixed; `Rules.Ranges` describes them.
  """

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.DistroSecurity.Rules.Ranges
  alias ServiceRadar.Inventory.PackageVersions.Kernel

  @impl true
  def affected(%{"ranges" => ranges}, installed, _package) do
    if Enum.all?([installed | Ranges.versions(ranges)], &match?({:ok, _}, Kernel.parse(&1))) do
      ranges
      |> Ranges.started(installed, &Kernel.compare/2)
      |> Ranges.decide(installed, &Kernel.compare/2)
    else
      :invalid_version
    end
  end

  def affected(_entry, _installed, _package), do: :invalid_version
end
