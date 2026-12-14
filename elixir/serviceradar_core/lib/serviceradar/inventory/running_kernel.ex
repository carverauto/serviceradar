defmodule ServiceRadar.Inventory.RunningKernel do
  @moduledoc """
  Selects the kernel that the vulnerabilities of a host are about.

  A host keeps its previous kernels installed, and after an update it runs the
  old one until it is restarted. Only the running kernel can be attacked, so the
  other ones are left out, together with the packages that are built with the
  kernel but do not contain its image.

  The agent marks each package that contains an image with the release of that
  kernel, and reports the release that is running. An agent that does neither,
  or a host that removed the package of its running kernel, leaves the newest
  installed kernel as the best answer.
  """

  alias ServiceRadar.Inventory.KernelPackage
  alias ServiceRadar.Inventory.PackageVersions

  @doc """
  The packages that remain of the current packages of any number of hosts.

  Every package is an identity of `EndpointPackageIdentity` with `:scan_ref` and
  `:running_kernel`. The running kernel gets `:next_kernel` when the host has a
  newer one that it will start the next time.
  """
  @spec select([map()]) :: [map()]
  def select(packages) do
    kernels =
      packages
      |> Enum.group_by(& &1.scan_ref)
      |> Enum.flat_map(fn {_scan_ref, installed} -> kernels(installed) end)
      |> Map.new(&{&1.id, &1})

    Enum.flat_map(packages, fn package ->
      if KernelPackage.kernel_package?(package),
        do: List.wrap(kernels[package.id]),
        else: [package]
    end)
  end

  defp kernels([%{running_kernel: running} | _] = installed) do
    images = images(installed)

    case {running, Enum.filter(images, &(running && &1.kernel_release == running))} do
      {"", _none} -> []
      {_release, []} -> newest_of_each_source(images)
      {_release, kernels} -> Enum.map(kernels, &put_next_kernel(&1, images))
    end
  end

  # The names of images are only looked at when the agent marked none. Debian
  # and Ubuntu also name empty packages like an image.
  defp images(installed) do
    case Enum.filter(installed, & &1.kernel_release) do
      [] ->
        Enum.filter(
          installed,
          &(KernelPackage.kernel_package?(&1) and not KernelPackage.support_package?(&1))
        )

      marked ->
        marked
    end
  end

  # A kernel file that no package installed may be a leftover. It counts only
  # when it is the running kernel.
  defp newest_of_each_source(images) do
    images
    |> Enum.reject(&(&1.package_type == "linux"))
    |> Enum.group_by(&{&1.package_type, &1.source_package})
    |> Enum.flat_map(fn {_source, installed} ->
      case newest(installed) do
        {:ok, newest} -> Enum.filter(installed, &(&1.installed_version == newest))
        :error -> installed
      end
    end)
  end

  defp put_next_kernel(running, images) do
    same_kind = Enum.filter(images, &(&1.package_type == running.package_type))

    case newest(same_kind) do
      {:ok, newest} when newest != running.installed_version ->
        Map.put(running, :next_kernel, Enum.find(same_kind, &(&1.installed_version == newest)))

      _running_is_newest ->
        running
    end
  end

  defp newest([%{package_type: type} | _] = images) do
    versions = Enum.map(images, & &1.installed_version)

    if Enum.all?(versions, &match?({:ok, _ordering}, compare(type, &1, &1))),
      do: {:ok, Enum.max(versions, &(compare(type, &1, &2) != {:ok, :lt}))},
      else: :error
  end

  defp compare("deb", left, right), do: PackageVersions.Debian.compare(left, right)
  defp compare("rpm", left, right), do: PackageVersions.Rpm.compare(left, right)
  defp compare("linux", left, right), do: PackageVersions.Kernel.compare(left, right)
  # apk keeps one version of each flavor, and the version does not tell which
  # flavor the host starts.
  defp compare(_type, _left, _right), do: {:error, :invalid_version}
end
