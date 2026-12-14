defmodule ServiceRadar.Inventory.ApkKernelPackageTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.KernelPackage

  defp support_package?(source, binary) do
    KernelPackage.support_package?(%{
      package_type: "apk",
      source_package: source,
      binary_package: binary
    })
  end

  test "every kernel image carries kernel findings, its headers and documentation do not" do
    for {source, image} <- [
          {"linux-lts", "linux-lts"},
          {"linux-lts", "linux-virt"},
          {"linux-rpi", "linux-rpi"}
        ] do
      refute support_package?(source, image)
      assert support_package?(source, image <> "-dev")
      assert support_package?(source, image <> "-doc")
    end

    assert support_package?("linux-headers", "linux-headers")
    assert support_package?("linux-tools", "perf")
  end

  test "packages that are not built from the kernel keep their own findings" do
    refute support_package?("linux-pam", "linux-pam-dev")
    refute support_package?("linux-firmware", "linux-firmware-other")
    refute support_package?("starforge", "starforge-dev")
  end
end
