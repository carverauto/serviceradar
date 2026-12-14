defmodule ServiceRadar.Inventory.DistroSecurity.Sources do
  @moduledoc """
  Which feed decides for which packages.

  A source's data applies only to packages of its own package type and
  namespace, read from the package manager's database. This table is the only
  place that says so: the matcher and the adjudicator both ask it.
  """

  alias ServiceRadar.Inventory.PackageVersions

  @enforce_keys [
    :provider,
    :feed_key,
    :authority,
    :package_type,
    :namespace,
    :package_manager,
    :versions
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          provider: String.t(),
          feed_key: String.t(),
          authority: String.t(),
          package_type: String.t(),
          namespace: String.t(),
          package_manager: String.t(),
          versions: module()
        }

  @doc "Every distribution source."
  @spec all() :: [t()]
  def all do
    [
      %__MODULE__{
        provider: "debian",
        feed_key: "debian-security-tracker",
        authority: "Debian Security Tracker",
        package_type: "deb",
        namespace: "debian",
        package_manager: "dpkg",
        versions: PackageVersions.Debian
      }
    ]
  end

  @spec fetch(String.t()) :: {:ok, t()} | :error
  def fetch(feed_key) do
    case Enum.find(all(), &(&1.feed_key == feed_key)) do
      nil -> :error
      source -> {:ok, source}
    end
  end

  @doc """
  The source that decides for a package, or `:error` when there is none.

  `package` carries the identity built by `EndpointPackageIdentity`. A package
  whose own evidence disagrees about its distribution is never decided.
  """
  @spec for_package(map()) :: {:ok, t()} | :error
  def for_package(%{source_package_explicit: true, conflicts: []} = package) do
    case Enum.find(all(), &source_of?(&1, package)) do
      nil -> :error
      source -> {:ok, source}
    end
  end

  def for_package(_package), do: :error

  defp source_of?(source, package) do
    package.authority == :qualified_purl and
      package.package_type == source.package_type and
      package.namespace == source.namespace and
      package[:package_manager] == source.package_manager
  end
end
