defmodule ServiceRadar.Inventory.EndpointSecurityCoverage do
  @moduledoc """
  Whether there is security data for what is installed on a device.

  Without it, a device without findings is not a device without
  vulnerabilities. The answer is for everyone who may see the packages of the
  device. It names a system and one of four states, and nothing else of the feed
  definition, which holds a credential reference, an address and an error text
  that only an operator may see.
  """

  import Ecto.Query

  alias ServiceRadar.Inventory.AdvisoryFeeds.Config
  alias ServiceRadar.Inventory.DistroSecurity.Sources
  alias ServiceRadar.Inventory.EndpointInventoryPackage
  alias ServiceRadar.Inventory.EndpointPackageIdentity
  alias ServiceRadar.Inventory.EndpointVulnerabilityAdjudicator
  alias ServiceRadar.Repo

  @system_types ~w(deb rpm apk alpm windows macos)
  @nvd_systems %{
    "brew" => "Homebrew packages (NVD feed)",
    "macapps" => "Mac applications (NVD feed)"
  }
  @nvd {"nvd", "nist-nvd2"}
  @ubuntu {"ubuntu", "ubuntu-osv-vex"}

  @typedoc """
  `:ready` is complete and fresh data, `:loading` a feed that has not completed
  a run recently, `:off` a feed that is turned off, and `:none` that no feed has
  the system.
  """
  @type state :: :ready | :loading | :off | :none

  @doc "The systems that the current packages of the device belong to."
  @spec for_device(term(), String.t(), DateTime.t()) :: [%{system: String.t(), state: state()}]
  def for_device(scope, device_uid, now \\ DateTime.utc_now()) when is_binary(device_uid) do
    if readable?(scope, device_uid) do
      feeds = feeds()

      device_uid
      |> representatives()
      |> Enum.flat_map(&system(&1, feeds, now))
      |> Enum.uniq()
      |> Enum.sort_by(& &1.system)
    else
      []
    end
  end

  defp readable?(scope, device_uid) do
    EndpointInventoryPackage
    |> Ash.Query.for_read(:current_by_device, %{device_uid: device_uid}, scope: scope)
    |> Ash.exists?(scope: scope)
  end

  # One package for each distribution and release that a package manager reports.
  defp representatives(device_uid) do
    Repo.all(
      from(p in "endpoint_inventory_packages",
        join: scan in "endpoint_inventory_scans",
        on: scan.id == p.scan_ref,
        where: p.current and p.device_uid == ^device_uid and not is_nil(p.purl),
        distinct: [
          p.package_manager,
          fragment("substring(? from '^pkg:[^/]+/([^/@\\?]+)/')", p.purl),
          fragment("substring(? from '[\\?&]distro=([^&#]+)')", p.purl)
        ],
        select: %{
          name: p.name,
          version: p.version,
          package_manager: p.package_manager,
          purl: p.purl,
          os:
            fragment(
              "COALESCE(?->'os', ?->'os', ?->'os', ?->'os_evidence')",
              p.evidence,
              p.metadata,
              scan.metadata,
              scan.metadata
            )
        }
      ),
      prefix: "platform"
    )
  end

  defp feeds do
    from(f in "vulnerability_feed_definitions",
      select: {{f.provider, f.feed_key}, map(f, [:enabled, :last_success_at, :metadata])}
    )
    |> Repo.all(prefix: "platform")
    |> Map.new()
  end

  defp system(%{os: os} = package, feeds, now) do
    identity =
      package
      |> EndpointPackageIdentity.from_package(os)
      |> Map.put(:package_manager, package.package_manager)

    case identity do
      %{package_type: type} when is_map_key(@nvd_systems, type) ->
        [%{system: @nvd_systems[type], state: feed_state(@nvd, feeds, now)}]

      %{package_type: type} when type in @system_types ->
        [distribution(identity, os || %{}, feeds, now)]

      _other ->
        []
    end
  end

  defp distribution(%{namespace: "ubuntu"}, os, feeds, now),
    do: %{system: name(os, "ubuntu"), state: feed_state(@ubuntu, feeds, now)}

  defp distribution(identity, os, feeds, now) do
    name = name(os, identity.namespace)

    with {:ok, source, namespace, release} <- Sources.for_release(identity),
         :ready <- feed_state({source.provider, source.feed_key}, feeds, now) do
      if listed?(source, namespace, release, identity),
        do: %{system: name, state: :ready},
        else: %{system: String.trim("#{name} #{os["version_id"]}"), state: :none}
    else
      :error -> %{system: name, state: :none}
      state -> %{system: name, state: state}
    end
  end

  # A source can have a distribution and not this release of it. Windows and
  # macOS are one package each, so there the package itself has to be listed.
  defp listed?(source, namespace, release, identity) do
    query =
      from(p in "distro_security_packages",
        where:
          p.feed_key == ^source.feed_key and p.namespace == ^namespace and p.release == ^release
      )

    query =
      if identity.package_type in ~w(windows macos),
        do: from(p in query, where: p.package_name == ^identity.binary_package),
        else: query

    Repo.exists?(query, prefix: "platform")
  end

  defp feed_state({_provider, feed_key} = feed, feeds, now) do
    case feeds[feed] do
      %{enabled: true} = definition ->
        cond do
          not Config.allowed?(feed_key) -> :off
          ready?(definition, now) -> :ready
          true -> :loading
        end

      _off_or_missing ->
        :off
    end
  end

  defp ready?(%{last_success_at: %NaiveDateTime{} = last_success_at, metadata: metadata}, now) do
    ttl = EndpointVulnerabilityAdjudicator.default_authority_ttl_seconds()

    is_integer(metadata["generation"]) and
      DateTime.diff(now, DateTime.from_naive!(last_success_at, "Etc/UTC")) <= ttl
  end

  defp ready?(_definition, _now), do: false

  defp name(%{"name" => name}, _namespace) when is_binary(name) and name != "",
    do: String.replace_suffix(name, " GNU/Linux", "")

  defp name(_os, namespace) when is_binary(namespace), do: String.capitalize(namespace)
  defp name(_os, _namespace), do: "this system"
end
