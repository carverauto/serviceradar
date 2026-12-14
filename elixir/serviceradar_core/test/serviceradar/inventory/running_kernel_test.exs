defmodule ServiceRadar.Inventory.RunningKernelTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.EndpointPackageIdentity
  alias ServiceRadar.Inventory.RunningKernel

  @managers %{"deb" => "dpkg", "rpm" => "rpm", "apk" => "apk", "linux" => "linux"}

  defp host(running_kernel, purls, scan_ref \\ "scan") do
    for "pkg:" <> rest = purl <- purls do
      %{purl: purl, package_manager: @managers[rest |> String.split("/") |> hd()]}
      |> EndpointPackageIdentity.from_package(nil)
      |> Map.merge(%{id: {scan_ref, purl}, scan_ref: scan_ref, running_kernel: running_kernel})
    end
  end

  defp deb(release, extra \\ ""),
    do:
      "pkg:deb/ubuntu/linux-image-#{release}-generic@#{release}.1?arch=amd64&distro=noble" <>
        "&source=linux-signed" <> extra

  defp marked_deb(release), do: deb(release, "&kernel=#{release}-generic")

  defp rpm(name, version, source, extra \\ ""),
    do:
      "pkg:rpm/almalinux/#{name}@#{version}?arch=x86_64&distro=almalinux-9.4" <>
        "&sourcerpm=#{source}-#{version}.src.rpm" <> extra

  defp selected(packages),
    do: packages |> RunningKernel.select() |> Enum.map(&{&1.binary_package, &1.installed_version})

  test "only the running kernel remains, and it names the one a restart would start" do
    packages =
      host("6.8.0-20-generic", [
        marked_deb("6.8.0-10"),
        marked_deb("6.8.0-20"),
        marked_deb("6.8.0-100"),
        "pkg:deb/ubuntu/linux-libc-dev@6.8.0-100.1?arch=amd64&distro=noble&source=linux",
        "pkg:deb/ubuntu/starforge@1.0-1?arch=amd64&distro=noble"
      ])

    assert [running, %{binary_package: "starforge"}] = RunningKernel.select(packages)
    assert running.installed_version == "6.8.0-20.1"
    assert running.next_kernel.installed_version == "6.8.0-100.1"
  end

  test "a host that runs its newest kernel needs no restart" do
    packages = host("6.8.0-20-generic", [marked_deb("6.8.0-10"), marked_deb("6.8.0-20")])

    assert [running] = RunningKernel.select(packages)
    refute is_map_key(running, :next_kernel)
  end

  # Debian names the package that only depends on the image like an image.
  test "a package named like an image but without one is left out" do
    meta =
      "pkg:deb/debian/linux-image-amd64@6.1.9-1?arch=amd64&distro=bookworm&source=linux-signed-amd64"

    image =
      "pkg:deb/debian/linux-image-6.1.0-9-amd64@6.1.9-1?arch=amd64&distro=bookworm" <>
        "&source=linux-signed-amd64&kernel=6.1.0-9-amd64"

    assert [{"linux-image-6.1.0-9-amd64", "6.1.9-1"}] =
             selected(host("6.1.0-9-amd64", [meta, image]))
  end

  test "without a report of the running kernel the newest one of each source remains" do
    packages =
      host(nil, [
        deb("6.8.0-20"),
        deb("6.8.0-100"),
        rpm("kernel-core", "5.14.0-400.el9", "kernel"),
        rpm("kernel-core", "5.14.0-1000.el9", "kernel"),
        rpm("kernel-rt-core", "5.14.0-500.el9", "kernel-rt"),
        rpm("kernel-modules", "5.14.0-1000.el9", "kernel")
      ])

    assert selected(packages) == [
             {"linux-image-6.8.0-100-generic", "6.8.0-100.1"},
             {"kernel-core", "5.14.0-1000.el9"},
             {"kernel-rt-core", "5.14.0-500.el9"}
           ]
  end

  test "the newest installed kernel remains when the running one is no longer installed" do
    packages = host("6.8.0-5-generic", [marked_deb("6.8.0-10"), marked_deb("6.8.0-20")])

    assert [{"linux-image-6.8.0-20-generic", _version}] = selected(packages)
  end

  test "Alpine's running flavor remains" do
    apk = fn name, release ->
      "pkg:apk/alpine/#{name}@6.6.#{release}-r0?arch=x86_64&distro=3.20.3&origin=#{name}"
    end

    packages =
      host("6.6.40-0-virt", [
        apk.("linux-lts", 41) <> "&kernel=6.6.41-0-lts",
        apk.("linux-virt", 40) <> "&kernel=6.6.40-0-virt",
        "pkg:apk/alpine/linux-headers@6.6-r0?arch=x86_64&distro=3.20.3&origin=linux-headers",
        "pkg:apk/alpine/linux-pam@1.6.0-r0?arch=x86_64&distro=3.20.3&origin=linux-pam"
      ])

    assert [%{binary_package: "linux-virt"} = kernel, %{binary_package: "linux-pam"}] =
             RunningKernel.select(packages)

    refute Map.has_key?(kernel, :next_kernel)
  end

  test "a container has no kernel of its own" do
    packages = host("", [marked_deb("6.8.0-10"), "pkg:deb/ubuntu/starforge@1.0-1?distro=noble"])

    assert [{"starforge", "1.0-1"}] = selected(packages)
  end

  test "a kernel that no package installed counts only while it is running" do
    handmade = "pkg:linux/Kernel@6.9.1-handmade?kernel=6.9.1-handmade"

    assert [{"Kernel", "6.9.1-handmade"}] =
             selected(host("6.9.1-handmade", [handmade, marked_deb("6.8.0-20")]))

    assert [{"linux-image-6.8.0-20-generic", _version}] =
             selected(host("6.8.0-20-generic", [handmade, marked_deb("6.8.0-20")]))

    assert [{"linux-image-6.8.0-20-generic", _version}] =
             selected(host(nil, [handmade, marked_deb("6.8.0-20")]))
  end

  test "every host has its own running kernel" do
    installed = [marked_deb("6.8.0-10"), marked_deb("6.8.0-20")]

    packages =
      host("6.8.0-10-generic", installed, "one") ++ host("6.8.0-20-generic", installed, "two")

    assert for(
             package <- RunningKernel.select(packages),
             do: {package.scan_ref, package.installed_version}
           ) ==
             [{"one", "6.8.0-10.1"}, {"two", "6.8.0-20.1"}]
  end
end
