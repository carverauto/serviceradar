defmodule ServiceRadar.Inventory.DistroSecurity.ReleasesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.Releases

  # A host, the OSV ecosystem with its updates, and whether these are only for
  # hosts that stay on one minor release.
  @same_release [
    {{"rhel", "9.4"}, "Red Hat:enterprise_linux:9::baseos", nil},
    {{"rhel", "9.4"}, "Red Hat:rhel_eus:9.4::appstream", 4},
    {{"rhel", "8.6"}, "Red Hat:rhel_aus:8.6::baseos", 6},
    {{"rhel", "7.9"}, "Red Hat:rhel_els:7", nil},
    {{"centos", "7"}, "Red Hat:enterprise_linux:7::server", nil},
    {{"almalinux", "9.4"}, "AlmaLinux:9", nil},
    {{"rocky", "8.10"}, "Rocky Linux:8", nil},
    {{"azurelinux", "3.0"}, "Azure Linux:3", nil},
    {{"suse", "15.6"}, "SUSE:Linux Enterprise Server 15 SP6", nil},
    {{"suse", "15.6"}, "SUSE:Linux Enterprise Module for Basesystem 15 SP6", nil},
    {{"suse", "15.4"}, "SUSE:Linux Enterprise Server 15 SP4-LTSS", nil},
    {{"suse", "16.0"}, "SUSE:Linux Enterprise Server 16.0", nil},
    {{"sle-micro", "5.5"}, "SUSE:Linux Enterprise Micro 5.5", nil},
    {{"opensuse-leap", "15.6"}, "openSUSE:Leap 15.6", nil},
    {{"opensuse-tumbleweed", "20990101"}, "openSUSE:Tumbleweed", nil}
  ]

  test "installed packages and published data arrive at the same release" do
    for {{id, version}, ecosystem, minor} <- @same_release do
      assert {namespace, release} = Releases.installed(%{namespace: id, release: version})
      assert {ecosystem, Releases.listed(namespace, ecosystem)} == {ecosystem, {release, minor}}
    end
  end

  test "another product of the same vendor is not a release" do
    refute Releases.listed("rhel", "Red Hat:openshift:4.16::el9")
    refute Releases.listed("suse", "SUSE:Manager Server 5.0")
    refute Releases.listed("suse", "SUSE:Linux Enterprise Server 15 SP6 Something Else")
  end

  test "a distribution nobody publishes data for has no release" do
    refute Releases.installed(%{namespace: "centos", release: "9"})
    refute Releases.installed(%{namespace: "fedora", release: "42"})
    refute Releases.installed(%{namespace: "rhel", release: nil})
  end
end
