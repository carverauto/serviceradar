defmodule ServiceRadar.Inventory.EndpointPackageIdentityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.EndpointPackageIdentity
  alias ServiceRadar.Inventory.KernelPackage

  @version "7:42.0~test1-0ubuntu99.7+fixture1"
  @encoded_version "7:42.0~test1-0ubuntu99.7%2Bfixture1"

  test "projects a qualified raw PURL and prefers it to purl_canonical" do
    package = %{
      purl:
        "pkg:deb/ubuntu/libexample42@#{@encoded_version}?arch=amd64&distro=noble&source=example-source&sourceversion=#{@encoded_version}",
      purl_canonical: "pkg:deb/debian/libexample42@wrong?arch=amd64",
      package_manager: "dpkg",
      name: "libexample42",
      version: @version,
      architecture: "amd64"
    }

    assert EndpointPackageIdentity.from_package(package, nil) == %{
             package_type: "deb",
             namespace: "ubuntu",
             release: "noble",
             binary_package: "libexample42",
             installed_version: @version,
             source_package: "example-source",
             source_version: @version,
             source_package_explicit: true,
             architecture: "amd64",
             version_scheme: "deb",
             authority: :qualified_purl,
             conflicts: [],
             kernel_release: nil
           }
  end

  test "falls back to canonical PURL but does not grant manager-only distro authority" do
    package = %{
      purl_canonical: "pkg:deb/debian/example-agent@#{@encoded_version}?arch=amd64",
      package_manager: "dpkg",
      name: "example-agent",
      version: @version,
      architecture: "amd64"
    }

    assert %{authority: :purl, namespace: "debian", release: nil, conflicts: []} =
             EndpointPackageIdentity.from_package(package, nil)

    assert %{authority: :manager_only, namespace: nil, release: nil, conflicts: []} =
             EndpointPackageIdentity.from_package(
               Map.delete(package, :purl_canonical),
               nil
             )
  end

  test "uses a qualified canonical PURL when the raw PURL is invalid" do
    package = %{
      purl: "not-a-purl",
      purl_canonical: "pkg:deb/ubuntu/example-agent@#{@encoded_version}?distro=noble",
      package_manager: "dpkg"
    }

    assert %{authority: :qualified_purl, namespace: "ubuntu", release: "noble"} =
             EndpointPackageIdentity.from_package(package, nil)
  end

  test "sourceversion alone does not make the fallback source package authoritative" do
    package = %{
      purl:
        "pkg:deb/ubuntu/libexample42@#{@encoded_version}?arch=amd64&distro=noble&sourceversion=#{@encoded_version}",
      name: "libexample42",
      version: @version
    }

    assert %{source_package: "libexample42", source_package_explicit: false} =
             EndpointPackageIdentity.from_package(package, nil)
  end

  # Source and version pairs as Ubuntu and Debian write them for signed images.
  test "a signed kernel image belongs to the kernel source it was built from" do
    for {namespace, release, purl_version, source, expected_source, expected_version} <- [
          {"ubuntu", "noble", "6.8.0-99.99", "linux-signed", "linux", "6.8.0-99.99"},
          {"ubuntu", "noble", "7.0.0-9.9~24.04.1", "linux-signed-hwe-7.0", "linux-hwe-7.0",
           "7.0.0-9.9~24.04.1"},
          {"debian", "bookworm", "6.1.999-1", "linux-signed-amd64&sourceversion=6.1.999%2B1",
           "linux", "6.1.999-1"}
        ] do
      package = %{
        purl:
          "pkg:deb/#{namespace}/linux-image-fixture@#{purl_version}?arch=amd64&distro=#{release}&source=#{source}",
        package_manager: "dpkg",
        name: "linux-image-fixture"
      }

      assert %{
               source_package: ^expected_source,
               source_version: ^expected_version,
               source_package_explicit: true
             } = EndpointPackageIdentity.from_package(package, nil)
    end
  end

  test "a Proxmox VE kernel is decided as the Ubuntu kernel it is built from" do
    package = %{
      purl:
        "pkg:deb/debian/proxmox-kernel-6.8.99-9-pve-signed@6.8.99-9?arch=amd64&distro=bookworm" <>
          "&source=proxmox-kernel-signed-6.8&kernel=6.8.99-9-pve&ubuntu_kernel=6.8.0-99.99",
      package_manager: "dpkg"
    }

    debian = %{"id" => "debian", "version_codename" => "bookworm"}

    assert %{
             namespace: "ubuntu",
             release: "noble",
             source_package: "linux",
             source_version: "6.8.0-99.99",
             source_package_explicit: true,
             installed_version: "6.8.99-9",
             conflicts: []
           } = identity = EndpointPackageIdentity.from_package(package, debian)

    refute KernelPackage.support_package?(identity)

    # Matching with NVD compares the identity with the host once more.
    assert %{conflicts: []} = EndpointPackageIdentity.reconcile(identity, debian)

    # The package is still one of the host's own distribution.
    other = %{"id" => "debian", "version_codename" => "trixie"}

    assert %{conflicts: [%{field: :release, package: "bookworm", os: "trixie"}]} =
             EndpointPackageIdentity.from_package(package, other)

    unknown_series = %{
      package
      | purl: String.replace(package.purl, "ubuntu_kernel=6.8.0", "ubuntu_kernel=2.6.0")
    }

    assert %{namespace: "debian", source_package: "proxmox-kernel-signed-6.8"} =
             EndpointPackageIdentity.from_package(unknown_series, debian)
  end

  # deb-control(5), "Source": the version is given in parentheses only when it
  # differs from the binary package's version.
  test "a deb source package without a version has the installed version" do
    package = %{
      purl:
        "pkg:deb/debian/libexample42@#{@encoded_version}?arch=amd64&distro=bookworm&source=example-source",
      name: "libexample42",
      version: @version
    }

    assert %{
             source_package: "example-source",
             source_package_explicit: true,
             source_version: @version
           } = EndpointPackageIdentity.from_package(package, nil)
  end

  # deb-control(5), "Source": the field is omitted when the source and binary
  # package names are the same.
  test "a dpkg package of a known release without a source qualifier is its own source" do
    package = %{
      purl: "pkg:deb/debian/example-agent@#{@encoded_version}?arch=amd64&distro=bookworm",
      package_manager: "dpkg",
      name: "example-agent",
      version: @version
    }

    assert %{
             source_package: "example-agent",
             source_package_explicit: true,
             source_version: @version
           } = EndpointPackageIdentity.from_package(package, nil)

    unknown_release = %{package | purl: "pkg:deb/debian/example-agent@#{@encoded_version}"}

    assert %{source_package_explicit: false} =
             EndpointPackageIdentity.from_package(unknown_release, nil)
  end

  test "does not invent a source version for a distinct source package of another type" do
    package = %{
      purl: "pkg:rpm/fedora/libexample@42.0?arch=x86_64&distro=fedora-42&source=example-source",
      name: "libexample",
      version: "42.0"
    }

    assert %{
             source_package: "example-source",
             source_package_explicit: true,
             source_version: nil
           } = EndpointPackageIdentity.from_package(package, nil)
  end

  describe "a package read from the rpm database" do
    defp rpm_identity(purl, os \\ nil),
      do: EndpointPackageIdentity.from_package(%{purl: purl, package_manager: "rpm"}, os)

    test "takes the epoch, the release and the source package from the PURL" do
      purl =
        "pkg:rpm/rhel/libstarforge@3.0.7-27.el9_4?arch=x86_64&distro=rhel-9.4&epoch=1" <>
          "&sourcerpm=star-forge-3.0.7-27.el9_4.src.rpm"

      assert %{
               package_type: "rpm",
               namespace: "rhel",
               release: "9.4",
               binary_package: "libstarforge",
               installed_version: "1:3.0.7-27.el9_4",
               source_package: "star-forge",
               source_version: "1:3.0.7-27.el9_4",
               source_package_explicit: true,
               architecture: "x86_64",
               authority: :qualified_purl,
               conflicts: []
             } = rpm_identity(purl, %{"id" => "rhel", "version_id" => "9.4"})
    end

    test "does not add a second epoch" do
      purl =
        "pkg:rpm/rhel/starforge@1:1.0-1?distro=rhel-9.4&epoch=1&sourcerpm=starforge-1.0-1.src.rpm"

      assert %{installed_version: "1:1.0-1", source_version: "1:1.0-1"} = rpm_identity(purl)
    end

    test "agrees with a host whose os-release uses another name" do
      for {namespace, distro, os_id} <- [
            {"suse", "sles-15.6", "sles"},
            {"azurelinux", "mariner-2.0", "mariner"}
          ] do
        purl =
          "pkg:rpm/#{namespace}/starforge@1.0-1?distro=#{distro}&sourcerpm=starforge-1.0-1.src.rpm"

        assert %{authority: :qualified_purl, conflicts: []} =
                 rpm_identity(purl, %{"id" => os_id})
      end
    end

    test "does not count as the distribution's package without its release" do
      assert %{authority: :purl} =
               rpm_identity("pkg:rpm/rhel/starforge@1.0-1?sourcerpm=starforge-1.0-1.src.rpm")
    end
  end

  describe "a package read from the apk database" do
    defp apk_identity(qualifiers) do
      EndpointPackageIdentity.from_package(
        %{
          purl: "pkg:apk/alpine/libstarforge@3.1.4_p2-r1?" <> qualifiers,
          package_manager: "apk"
        },
        %{"id" => "alpine", "version_id" => "3.20.3"}
      )
    end

    test "belongs to its origin, which has the same version" do
      assert %{
               package_type: "apk",
               namespace: "alpine",
               release: "3.20.3",
               binary_package: "libstarforge",
               installed_version: "3.1.4_p2-r1",
               source_package: "star-forge",
               source_version: "3.1.4_p2-r1",
               source_package_explicit: true,
               architecture: "x86_64",
               authority: :qualified_purl,
               conflicts: []
             } = apk_identity("arch=x86_64&distro=3.20.3&origin=star-forge")
    end

    test "has no known source package without an origin" do
      assert %{source_package_explicit: false} = apk_identity("arch=x86_64&distro=3.20.3")
    end

    test "does not count as the distribution's package without its release" do
      assert %{authority: :purl} = apk_identity("arch=x86_64&origin=star-forge")
    end
  end

  test "Windows and macOS are named by their own PURL and agree with the system" do
    for {purl, os} <- [
          {"pkg:windows/microsoft/windows-11-24h2@10.0.26100.1",
           %{"id" => "windows", "version_id" => "10.0.26100.1"}},
          {"pkg:macos/apple/macos@98.4", %{"id" => "macos", "version_id" => "98.4"}}
        ] do
      assert %{authority: :qualified_purl, conflicts: []} =
               EndpointPackageIdentity.from_package(%{purl: purl}, os)
    end

    assert %{authority: :purl} =
             EndpointPackageIdentity.from_package(%{purl: "pkg:macos/apple/macos"}, nil)
  end

  test "does not grant Ubuntu distro authority to a cross-ecosystem PURL" do
    package = %{
      purl: "pkg:rpm/ubuntu/example-agent@42.0?arch=x86_64&distro=noble",
      name: "example-agent",
      version: "42.0"
    }

    assert %{package_type: "rpm", namespace: "ubuntu", authority: :purl} =
             EndpointPackageIdentity.from_package(package, nil)
  end

  test "retains provider and comparable release conflicts in deterministic order" do
    package = %{
      purl: "pkg:deb/ubuntu/example-agent@#{@encoded_version}?distro=noble",
      package_manager: "dpkg"
    }

    assert %{authority: :qualified_purl, conflicts: conflicts} =
             EndpointPackageIdentity.from_package(package, %{
               "id" => "debian",
               "version_codename" => "bookworm"
             })

    assert conflicts == [
             %{field: :namespace, package: "ubuntu", os: "debian"},
             %{field: :release, package: "noble", os: "bookworm"}
           ]
  end

  test "does not compare a numeric OS version to a PURL codename" do
    package = %{
      purl: "pkg:deb/ubuntu/example-agent@#{@encoded_version}?distro=noble",
      package_manager: "dpkg"
    }

    assert %{conflicts: []} =
             EndpointPackageIdentity.from_package(package, %{
               namespace: "ubuntu",
               version_id: "24.04"
             })
  end

  test "checks every provider alias so a benign alias cannot mask a mismatch" do
    package = %{
      purl: "pkg:deb/ubuntu/example-agent@#{@encoded_version}?distro=noble",
      package_manager: "dpkg"
    }

    assert %{conflicts: [%{field: :namespace, package: "ubuntu", os: "debian"}]} =
             EndpointPackageIdentity.from_package(package, %{
               namespace: "ubuntu",
               id: "debian",
               provider: "debian"
             })
  end

  test "checks every comparable release alias despite an incomparable numeric value" do
    package = %{
      purl: "pkg:deb/ubuntu/example-agent@#{@encoded_version}?distro=noble",
      package_manager: "dpkg"
    }

    assert %{conflicts: [%{field: :release, package: "noble", os: "jammy"}]} =
             EndpointPackageIdentity.from_package(package, %{
               namespace: "ubuntu",
               version_id: "22.04",
               version_codename: "jammy"
             })
  end
end
