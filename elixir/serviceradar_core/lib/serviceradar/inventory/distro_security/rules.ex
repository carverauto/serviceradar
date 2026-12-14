defmodule ServiceRadar.Inventory.DistroSecurity.Rules do
  @moduledoc """
  Decides what one entry of a distribution record means for an installed
  package. Each package format has its own module, because each has its own
  version ordering and its own way to name parallel fixes.
  """

  @typedoc """
  The meaning, with the version that contains the fix when the source names one.

  `:no_statement` means that the source says nothing about the installed build,
  for example because it lists only other version streams of a module.
  """
  @type outcome ::
          {:affected | :fixed, String.t() | nil}
          | :not_affected
          | :under_investigation
          | :no_statement
          | :invalid_version

  @doc "What an `affected` entry means for `installed`, a version of the package."
  @callback affected(entry :: map(), installed :: String.t() | nil, package :: map()) :: outcome()

  @doc "What `entry` means for `installed` by the rules of one package format."
  @spec decide(module(), map(), String.t() | nil, map()) :: outcome()
  def decide(_rules, %{"status" => "not_affected"}, _installed, _package), do: :not_affected

  def decide(_rules, %{"status" => "under_investigation"}, _installed, _package),
    do: :under_investigation

  def decide(rules, %{"status" => "affected"} = entry, installed, package),
    do: rules.affected(entry, installed, package)
end
