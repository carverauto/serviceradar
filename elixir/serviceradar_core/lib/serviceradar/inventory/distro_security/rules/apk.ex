defmodule ServiceRadar.Inventory.DistroSecurity.Rules.Apk do
  @moduledoc """
  Decides between the version ranges Alpine publishes for one problem.

  An entry has `"ranges"`; `Rules.Ranges` describes them. An entry with text that
  is not a version is not decided: Alpine's data has a few typing errors, such as
  `0.8.21.r2`.
  """

  @behaviour ServiceRadar.Inventory.DistroSecurity.Rules

  alias ServiceRadar.Inventory.DistroSecurity.Rules.Ranges
  alias ServiceRadar.Inventory.PackageVersions.Apk

  # Alpine names this as the fix of a problem that its package never had.
  @never_affected ~w(0 0-r0)

  @impl true
  def affected(%{"ranges" => ranges}, installed, _package) do
    if Enum.all?([installed | Ranges.versions(ranges)], &match?({:ok, _}, Apk.parse(&1))) do
      ranges
      |> Enum.reject(&(&1["fixed"] in @never_affected))
      |> Ranges.started(installed, &Apk.compare/2)
      |> Ranges.decide(installed, &Apk.compare/2)
    else
      :invalid_version
    end
  end
end
