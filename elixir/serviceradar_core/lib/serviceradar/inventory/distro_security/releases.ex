defmodule ServiceRadar.Inventory.DistroSecurity.Releases do
  @moduledoc """
  Names the distribution release of installed packages and of published data.

  Both sides must arrive at the same `{namespace, release}`, so both mappings
  are in this module. `installed/1` reads the identity built by
  `EndpointPackageIdentity`; `listed/2` reads an OSV ecosystem name.
  """

  @no_release "all"

  @red_hat_rebuilds ~w(almalinux rocky)
  @sles ~w(suse sled sles_sap)
  @sles_micro ~w(sle-micro sl-micro)

  # Red Hat supports some minor releases longer than the others, with updates
  # that other hosts do not get.
  @red_hat_minor_support ~r/\A(?:rhel_(?:eus|eus_long_life|aus|tus|e4s)|enterprise_linux_eus):(\d+)\.(\d+)/
  @red_hat ~r/\A(?:enterprise_linux|rhel_els|rhel_extras|rhel_extras_rt|rhel_extras_rt_els):(\d+)/
  @red_hat_collections ~r/\Arhel_software_collections:.*::el(\d+)\z/

  @sles_product ~r/\ASUSE:(?:Linux Enterprise|Package Hub).* (\d+)(?:\.(\d+)|[ -]SP(\d+))?(?:[ -](?:LTSS|ESPOS|BCL)[-A-Z ]*)?\z/
  @sles_micro_product ~r/\ASUSE:Linux (?:Enterprise )?Micro (\d+\.\d+)\z/
  @alpine_release ~r/\A(\d+\.\d+)(?:\.\d+)?\z/

  @doc "The release of the records of a source that has no releases."
  @spec no_release() :: String.t()
  def no_release, do: @no_release

  @doc "The `{namespace, release}` of an installed package, or nil when it names none."
  @spec installed(map()) :: {String.t(), String.t()} | nil
  # kernel.org numbers its releases once for everybody.
  def installed(%{package_type: "linux"}), do: {"linux", @no_release}

  def installed(%{namespace: "microsoft"}), do: {"microsoft", @no_release}

  # The version of macOS names its release.
  def installed(%{namespace: "apple", installed_version: version}) when is_binary(version),
    do: {"apple", major(version)}

  def installed(%{namespace: namespace, release: release})
      when is_binary(namespace) and is_binary(release),
      do: installed(namespace, release)

  def installed(_package), do: nil

  defp installed("debian", codename), do: {"debian", codename}
  defp installed("rhel", version), do: {"rhel", major(version)}

  # CentOS Linux was a rebuild of Red Hat Enterprise Linux. CentOS Stream, which
  # is all there is since release 9, has its own builds, and nobody publishes
  # security data for them.
  defp installed("centos", version) do
    if major(version) in ~w(6 7 8), do: {"rhel", major(version)}
  end

  defp installed(namespace, version) when namespace in @red_hat_rebuilds,
    do: {namespace, major(version)}

  defp installed("azurelinux", version), do: {"azurelinux", major(version)}
  defp installed(namespace, version) when namespace in @sles, do: {"suse", version}

  defp installed(namespace, version) when namespace in @sles_micro,
    do: {"suse", "micro-#{version}"}

  defp installed("opensuse-leap", version), do: {"opensuse", version}
  defp installed("opensuse-leap-micro", version), do: {"opensuse", "micro-#{version}"}
  defp installed("opensuse-tumbleweed", _snapshot), do: {"opensuse", "tumbleweed"}

  # The development branch (3.23.0_alpha20990101) is ahead of the data for the
  # release it will become.
  defp installed("alpine", version) do
    with [branch] <- capture(@alpine_release, version), do: {"alpine", "v" <> branch}
  end

  defp installed(_namespace, _release), do: nil

  @doc """
  The release of an OSV ecosystem in the data of `namespace`, or nil when the
  ecosystem is another product.

  The second element is the minor release when the data is only for hosts that
  stay on that minor release.
  """
  @spec listed(String.t(), String.t()) :: {String.t(), non_neg_integer() | nil} | nil
  def listed("linux", "Linux"), do: {@no_release, nil}
  def listed("alpine", "Alpine:" <> release), do: {release, nil}
  def listed("almalinux", "AlmaLinux:" <> major), do: {major, nil}
  def listed("rocky", "Rocky Linux:" <> major), do: {major, nil}
  def listed("azurelinux", "Azure Linux:" <> major), do: {major, nil}
  def listed("opensuse", "openSUSE:Tumbleweed"), do: {"tumbleweed", nil}
  def listed("opensuse", "openSUSE:Leap Micro " <> version), do: {"micro-#{version}", nil}

  def listed("opensuse", "openSUSE:Leap " <> version),
    do: {String.replace_suffix(version, " NonFree", ""), nil}

  def listed("rhel", "Red Hat:" <> product) do
    case capture(@red_hat_minor_support, product) do
      [major, minor] ->
        {major, String.to_integer(minor)}

      nil ->
        with [major] <- capture(@red_hat, product) || capture(@red_hat_collections, product),
             do: {major, nil}
    end
  end

  def listed("suse", ecosystem) do
    case {capture(@sles_micro_product, ecosystem), capture(@sles_product, ecosystem)} do
      {[version], _product} -> {"micro-#{version}", nil}
      {nil, [major]} -> {major, nil}
      {nil, [major, "", service_pack]} -> {"#{major}.#{service_pack}", nil}
      {nil, [major, minor]} -> {"#{major}.#{minor}", nil}
      {nil, nil} -> nil
    end
  end

  def listed(_namespace, _ecosystem), do: nil

  defp capture(regex, text), do: Regex.run(regex, text, capture: :all_but_first)

  defp major(version), do: version |> String.split(".") |> hd()
end
