defmodule ServiceRadar.Inventory.DistroSecurity.Sources do
  @moduledoc """
  The feeds of the distributions, Windows and macOS: where each one is
  downloaded, which module reads it, and which packages it decides for.

  A source's data applies only to packages of its own package type and
  namespace, read from the package manager's database. This table is the only
  place that says so: the feed registry, the feed worker, the matcher and the
  adjudicator all ask it.

  The kernels of kernel.org are in it like a distribution with one package. They
  are decided only for a kernel that no package manager installed: a
  distribution adds fixes to its kernel without changing the release number.
  """

  alias ServiceRadar.Inventory.DistroSecurity.DebianTracker
  alias ServiceRadar.Inventory.DistroSecurity.MicrosoftUpdates
  alias ServiceRadar.Inventory.DistroSecurity.OsvArchive
  alias ServiceRadar.Inventory.DistroSecurity.Releases
  alias ServiceRadar.Inventory.DistroSecurity.Rules
  alias ServiceRadar.Inventory.DistroSecurity.SofaFeed

  @enforce_keys [
    :provider,
    :feed_key,
    :display_name,
    :url,
    :reader,
    :authority,
    :package_type,
    :namespace,
    :package_manager,
    :package_names,
    :rules
  ]
  defstruct @enforce_keys ++ [layout: :file, refresh_interval_seconds: 21_600]

  @typedoc """
  `namespace` is the distribution the records are stored under.
  `package_names` tells whether the source lists the packages that are installed
  (`:binary`) or the source packages they were built from (`:source`).
  `layout` tells whether the address has all data (`:file`) or an index of
  documents that the reader names (`:index`).
  """
  @type t :: %__MODULE__{
          provider: String.t(),
          feed_key: String.t(),
          display_name: String.t(),
          url: String.t(),
          reader: module(),
          authority: String.t(),
          package_type: String.t(),
          namespace: String.t(),
          package_manager: String.t(),
          package_names: :binary | :source,
          rules: module(),
          layout: :file | :index,
          refresh_interval_seconds: pos_integer()
        }

  @typedoc "The namespace, release and package name of a stored record."
  @type scope :: {String.t(), String.t(), String.t()}

  @doc "Every distribution source."
  @spec all() :: [t()]
  def all do
    [
      %__MODULE__{
        provider: "debian",
        feed_key: "debian-security-tracker",
        display_name: "Debian Security Tracker",
        url: "https://security-tracker.debian.org/tracker/data/json",
        reader: DebianTracker,
        authority: "Debian Security Tracker",
        package_type: "deb",
        namespace: "debian",
        package_manager: "dpkg",
        package_names: :source,
        rules: Rules.Deb
      },
      osv("redhat", "Red Hat Security Data", "Red%20Hat", "rhel", :binary),
      osv("almalinux", "AlmaLinux Security Advisories", "AlmaLinux", "almalinux", :binary),
      osv("rockylinux", "Rocky Linux Security Advisories", "Rocky%20Linux", "rocky", :binary),
      osv("suse", "SUSE Security Advisories", "SUSE", "suse", :binary),
      osv("opensuse", "openSUSE Security Advisories", "openSUSE", "opensuse", :binary),
      osv("azurelinux", "Azure Linux Security Data", "Azure%20Linux", "azurelinux", :source),
      %{
        osv("linux", "Linux Kernel Security Data", "Linux", "linux", :binary)
        | package_type: "linux",
          package_manager: "linux",
          rules: Rules.Kernel
      },
      %{
        osv("alpine", "Alpine Linux Security Data", "Alpine", "alpine", :source)
        | package_type: "apk",
          package_manager: "apk",
          rules: Rules.Apk
      },
      %__MODULE__{
        provider: "microsoft",
        feed_key: "microsoft-security-updates",
        display_name: "Microsoft Security Update Guide",
        url: "https://api.msrc.microsoft.com/cvrf/v3.0/updates",
        reader: MicrosoftUpdates,
        authority: "Microsoft Security Update Guide",
        package_type: "windows",
        namespace: "microsoft",
        package_manager: "windows",
        package_names: :binary,
        rules: Rules.Windows,
        layout: :index,
        # Each run downloads every document since 2016. Microsoft revises about
        # ten of them a day.
        refresh_interval_seconds: 86_400
      },
      %__MODULE__{
        provider: "sofa",
        feed_key: "sofa-macos",
        display_name: "SOFA macOS Security Releases",
        url: "https://sofafeed.macadmins.io/v2/macos_data_feed.json",
        reader: SofaFeed,
        authority: "SOFA macOS Security Releases",
        package_type: "macos",
        namespace: "apple",
        package_manager: "macos",
        package_names: :binary,
        rules: Rules.MacOS
      }
    ]
  end

  defp osv(provider, display_name, ecosystem, namespace, package_names) do
    %__MODULE__{
      provider: provider,
      feed_key: provider <> "-osv",
      display_name: display_name,
      url: "https://storage.googleapis.com/osv-vulnerabilities/#{ecosystem}/all.zip",
      reader: OsvArchive,
      authority: display_name,
      package_type: "rpm",
      namespace: namespace,
      package_manager: "rpm",
      package_names: package_names,
      rules: Rules.Rpm
    }
  end

  @spec fetch(String.t()) :: {:ok, t()} | :error
  def fetch(feed_key) do
    case Enum.find(all(), &(&1.feed_key == feed_key)) do
      nil -> :error
      source -> {:ok, source}
    end
  end

  @doc """
  The source that decides for a package and the record it decides with, or
  `:error` when there is none.

  `package` carries the identity built by `EndpointPackageIdentity`. A package
  whose own evidence disagrees about its distribution is never decided.
  """
  @spec for_package(map()) :: {:ok, t(), scope()} | :error
  def for_package(%{authority: :qualified_purl, conflicts: []} = package) do
    with {namespace, release} <- Releases.installed(package),
         %__MODULE__{} = source <- find(namespace, package),
         name when is_binary(name) <- package_name(source, package) do
      {:ok, source, {namespace, release, name}}
    else
      _none -> :error
    end
  end

  def for_package(_package), do: :error

  @doc """
  The source for the packages of the release `package` belongs to, with the
  namespace and release in its data, or `:error` when there is none.
  """
  @spec for_release(map()) :: {:ok, t(), String.t(), String.t()} | :error
  def for_release(package) do
    with {namespace, release} <- Releases.installed(package),
         %__MODULE__{} = source <- find(namespace, package) do
      {:ok, source, namespace, release}
    else
      _none -> :error
    end
  end

  defp find(namespace, package), do: Enum.find(all(), &source_of?(&1, namespace, package))

  @doc "The version of the package that the source's versions are compared with."
  @spec installed_version(t(), map()) :: String.t() | nil
  def installed_version(%__MODULE__{package_names: :source}, package), do: package.source_version

  def installed_version(%__MODULE__{package_names: :binary}, package),
    do: package.installed_version

  defp source_of?(source, namespace, package) do
    package.package_type == source.package_type and
      namespace == source.namespace and
      package[:package_manager] == source.package_manager
  end

  # A source package that is only assumed from the binary name is not evidence.
  defp package_name(%{package_names: :binary}, package), do: package.binary_package

  defp package_name(%{package_names: :source}, package),
    do: if(package.source_package_explicit, do: package.source_package)
end
