defmodule ServiceRadar.Inventory.EndpointPackageIdentity do
  @moduledoc false

  alias ServiceRadar.Inventory.DebKernelPackage
  alias ServiceRadar.Inventory.PackageUrl
  alias ServiceRadar.Inventory.ProxmoxKernelPackage

  @spec from_package(map(), map() | nil) :: map()
  def from_package(package, os) when is_map(package) do
    case package_url(package) do
      {:ok, %{type: "rpm", qualifiers: %{"sourcerpm" => _}} = components, authority} ->
        from_rpm(components, package, os, authority)

      {:ok, components, authority} ->
        components
        |> from_components(package, os, authority)
        |> built_from_ubuntu(components.qualifiers["ubuntu_kernel"])

      :error ->
        reconcile(manager_only(package), os)
    end
  end

  def from_package(_package, _os), do: manager_only(%{})

  @spec reconcile(map(), map() | nil) :: map()
  def reconcile(identity, os) when is_map(identity) do
    existing_conflicts =
      identity
      |> value(:conflicts)
      |> List.wrap()

    reconciled_conflicts =
      identity
      |> identity_conflicts(os)
      |> Kernel.++(existing_conflicts)
      |> Enum.uniq()
      |> Enum.sort_by(&conflict_sort_key/1)

    identity
    |> Map.delete("conflicts")
    |> Map.put(:conflicts, reconciled_conflicts)
  end

  def reconcile(identity, _os), do: identity

  defp package_url(package) do
    Enum.find_value([value(package, :purl), value(package, :purl_canonical)], :error, fn
      purl when is_binary(purl) ->
        case PackageUrl.parse(purl) do
          {:ok, components} -> {:ok, components, purl_authority(components)}
          :error -> nil
        end

      _ ->
        nil
    end)
  end

  defp from_components(components, package, os, authority) do
    namespace = List.first(components.namespace)
    release = Map.get(components.qualifiers, "distro")
    source_qualifier = nonblank_qualifier(components.qualifiers, source_key(components.type))
    source_version_qualifier = nonblank_qualifier(components.qualifiers, "sourceversion")
    binary_package = components.name || value(package, :name)

    source_version =
      cond do
        source_version_qualifier ->
          source_version_qualifier

        # dpkg writes "Source: name (version)" only when the source version
        # differs from the binary version (deb-control(5)), so a deb PURL that
        # names a source without a version has the installed version. All packages
        # that one APKBUILD builds have its version. Other package types give no
        # such guarantee.
        components.type in ["deb", "apk"] ->
          components.version

        source_qualifier && not same_token?(source_qualifier, binary_package) ->
          nil

        true ->
          components.version
      end

    {source_package, source_version} =
      kernel_source(
        components,
        source_qualifier || binary_package,
        source_version
      )

    reconcile(
      %{
        package_type: components.type,
        namespace: namespace,
        release: release,
        binary_package: binary_package,
        installed_version: components.version || value(package, :version),
        source_package: source_package,
        source_version: source_version,
        source_package_explicit: not is_nil(source_qualifier) or dpkg_record?(package, authority),
        kernel_release: nonblank_qualifier(components.qualifiers, "kernel"),
        architecture: Map.get(components.qualifiers, "arch") || value(package, :architecture),
        version_scheme: version_scheme(components.type),
        authority: authority,
        conflicts: []
      },
      os
    )
  end

  # apk names the source package the origin.
  defp source_key("apk"), do: "origin"
  defp source_key(_type), do: "source"

  # An rpm PURL written from the rpm database has the epoch, the source package
  # file and the release (`rhel-9.4`, the id and version of os-release) in
  # qualifiers.
  defp from_rpm(components, package, os, authority) do
    {source_package, source_version} = source_rpm(components.qualifiers["sourcerpm"])

    reconcile(
      %{
        package_type: "rpm",
        namespace: List.first(components.namespace),
        release: release_version(components.qualifiers["distro"]),
        binary_package: components.name,
        installed_version: with_epoch(components.version, components.qualifiers),
        source_package: source_package,
        source_version: with_epoch(source_version, components.qualifiers),
        source_package_explicit: not is_nil(source_package),
        kernel_release: nonblank_qualifier(components.qualifiers, "kernel"),
        architecture: Map.get(components.qualifiers, "arch") || value(package, :architecture),
        version_scheme: version_scheme("rpm"),
        authority: authority,
        conflicts: []
      },
      os
    )
  end

  defp release_version(nil), do: nil
  defp release_version(distro), do: Regex.replace(~r/\A[a-z_-]+-(?=\d)/, distro, "")

  # The epoch is set in the spec file, so the source package has it too, but no
  # rpm file name contains it.
  defp with_epoch(version, %{"epoch" => epoch})
       when is_binary(version) and epoch not in ["", "0"] do
    if String.contains?(version, ":"), do: version, else: "#{epoch}:#{version}"
  end

  defp with_epoch(version, _qualifiers), do: version

  # `name-version-release.src.rpm`; neither version nor release contains a dash.
  defp source_rpm(file) do
    case Regex.run(~r/\A(.+)-([^-]+-[^-]+)\.(?:no)?src\.rpm\z/, file, capture: :all_but_first) do
      [name, version] -> {name, version}
      nil -> {nil, nil}
    end
  end

  # Security data lists a signed kernel image under the source it was built
  # from. The signing package's own version is not comparable (Debian writes
  # 6.1.140+1 for a 6.1.140-1 kernel); the image has the kernel's version.
  defp kernel_source(%{type: "deb", version: version}, source_package, source_version) do
    case DebKernelPackage.signed_from(source_package) do
      {:ok, kernel_source} -> {kernel_source, version}
      :error -> {source_package, source_version}
    end
  end

  defp kernel_source(_components, source_package, source_version),
    do: {source_package, source_version}

  # The security data for the kernel of Proxmox VE is the data of the Ubuntu
  # kernel it is built from. The package itself belongs to the distribution of
  # the host, so that is what the host's own evidence is compared with.
  defp built_from_ubuntu(%{conflicts: []} = identity, version) do
    case ProxmoxKernelPackage.built_from(version) do
      {:ok, release, version} ->
        Map.merge(identity, %{
          namespace: "ubuntu",
          release: release,
          source_package: "linux",
          source_version: version,
          source_package_explicit: true,
          packaged_for: Map.take(identity, [:namespace, :release])
        })

      :error ->
        identity
    end
  end

  defp built_from_ubuntu(identity, _version), do: identity

  defp manager_only(package) do
    %{
      package_type: manager_type(value(package, :package_manager) || value(package, :manager)),
      namespace: nil,
      release: nil,
      binary_package: value(package, :name),
      installed_version: value(package, :version),
      source_package: value(package, :name),
      source_version: value(package, :version),
      source_package_explicit: false,
      kernel_release: nil,
      architecture: value(package, :architecture),
      version_scheme:
        manager_version_scheme(value(package, :package_manager) || value(package, :manager)),
      authority: :manager_only,
      conflicts: []
    }
  end

  # dpkg omits the Source field when the source and binary names are equal
  # (deb-control(5)). In a PURL read from the dpkg database of an identified
  # release, a missing source qualifier therefore states the source name. A
  # PURL without that evidence may simply have lost it.
  defp dpkg_record?(package, :qualified_purl) do
    normalize_token(value(package, :package_manager) || value(package, :manager)) == "dpkg"
  end

  defp dpkg_record?(_package, _authority), do: false

  defp purl_authority(%{type: "deb", namespace: [namespace | _], qualifiers: qualifiers})
       when namespace in ["ubuntu", "debian"] do
    if Map.has_key?(qualifiers, "distro"), do: :qualified_purl, else: :purl
  end

  defp purl_authority(%{
         type: "rpm",
         version: version,
         namespace: [_ | _],
         qualifiers: %{"distro" => distro, "sourcerpm" => _}
       })
       when is_binary(version) and distro != "", do: :qualified_purl

  # The agent read it from the kernel itself.
  defp purl_authority(%{type: "linux", version: version, qualifiers: %{"kernel" => _}})
       when is_binary(version),
       do: :qualified_purl

  defp purl_authority(%{type: "apk", namespace: [_ | _], qualifiers: %{"distro" => distro}})
       when distro != "",
       do: :qualified_purl

  # The agent reads the version from the system itself.
  defp purl_authority(%{type: type, version: version, namespace: [namespace]})
       when {type, namespace} in [{"windows", "microsoft"}, {"macos", "apple"}] and
              is_binary(version),
       do: :qualified_purl

  defp purl_authority(_components), do: :purl

  defp nonblank_qualifier(qualifiers, key) do
    case Map.get(qualifiers, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          normalized -> normalized
        end

      _missing ->
        nil
    end
  end

  defp same_token?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(String.trim(left)) == String.downcase(String.trim(right))

  defp same_token?(_left, _right), do: false

  defp identity_conflicts(identity, os) do
    identity = value(identity, :packaged_for) || identity

    namespace_conflicts =
      os
      |> evidence_values([:namespace, :id, :provider])
      |> Enum.map(&purl_namespace/1)
      |> Enum.flat_map(&conflict(value(identity, :namespace), &1, :namespace))

    release_conflicts =
      os
      |> evidence_values([:release, :version_id, :version_codename])
      |> Enum.flat_map(&conflict(value(identity, :release), &1, :release))

    namespace_conflicts ++ release_conflicts
  end

  # The PURL namespaces that differ from the id of the system.
  defp purl_namespace("sles"), do: "suse"
  defp purl_namespace("mariner"), do: "azurelinux"
  defp purl_namespace("windows"), do: "microsoft"
  defp purl_namespace("macos"), do: "apple"
  defp purl_namespace(id), do: id

  defp conflict(nil, _os_value, _field), do: []
  defp conflict(_package_value, nil, _field), do: []

  defp conflict(package_value, os_value, :release) do
    package_value = normalize_token(package_value)
    os_value = normalize_token(os_value)
    vocabulary = release_vocabulary(package_value)

    if package_value == os_value or vocabulary == :unsupported or
         vocabulary != release_vocabulary(os_value) do
      []
    else
      [%{field: :release, package: package_value, os: os_value}]
    end
  end

  defp conflict(package_value, os_value, field) do
    if normalize_token(package_value) == os_value do
      []
    else
      [%{field: field, package: normalize_token(package_value), os: os_value}]
    end
  end

  defp evidence_values(os, keys) when is_map(os) do
    keys
    |> Enum.flat_map(fn key -> [Map.get(os, key), Map.get(os, Atom.to_string(key))] end)
    |> Enum.map(&normalize_token/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp evidence_values(_os, _keys), do: []

  defp conflict_sort_key(conflict) do
    field = Map.get(conflict, :field) || Map.get(conflict, "field")
    os = Map.get(conflict, :os) || Map.get(conflict, "os")
    {field_rank(field), os, inspect(conflict)}
  end

  defp field_rank(:namespace), do: 0
  defp field_rank("namespace"), do: 0
  defp field_rank(:release), do: 1
  defp field_rank("release"), do: 1
  defp field_rank(_field), do: 2

  defp version_scheme(type) when type in ["deb", "rpm", "apk"], do: type
  defp version_scheme(_type), do: nil

  defp manager_type("dpkg"), do: "deb"
  defp manager_type(manager), do: normalize_token(manager)

  defp manager_version_scheme("dpkg"), do: "deb"
  defp manager_version_scheme("rpm"), do: "rpm"
  defp manager_version_scheme("apk"), do: "apk"
  defp manager_version_scheme(_manager), do: nil

  defp release_vocabulary(value) when is_binary(value) do
    cond do
      Regex.match?(~r/\A\d+(?:\.\d+)*\z/, value) -> :numeric
      Regex.match?(~r/\A[a-z][a-z0-9_-]*\z/, value) -> :codename
      true -> :unsupported
    end
  end

  defp release_vocabulary(_value), do: :unsupported

  defp value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp value(_map, _key), do: nil

  defp normalize_token(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()
    if value == "", do: nil, else: value
  end

  defp normalize_token(_value), do: nil
end
