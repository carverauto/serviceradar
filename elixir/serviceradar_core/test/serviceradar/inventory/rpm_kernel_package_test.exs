defmodule ServiceRadar.Inventory.RpmKernelPackageTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.RpmKernelPackage

  # {distribution, release, source package, the packages with the image, others}
  @kernels [
    {"rhel", "9.4", "kernel", ~w(kernel-core kernel-rt-core kernel-uki-virt),
     ~w(kernel kernel-modules-core kernel-modules kernel-headers kernel-tools bpftool)},
    {"almalinux", "8.10", "kernel-rt", ~w(kernel-rt-core), ~w(kernel-rt kernel-rt-devel)},
    {"centos", "7", "kernel", ~w(kernel), ~w(kernel-headers kernel-tools perf)},
    {"suse", "15.6", "kernel-default", ~w(kernel-default),
     ~w(kernel-default-devel kernel-default-extra)},
    {"suse", "15.6", "kernel-source", [], ~w(kernel-devel kernel-macros)},
    {"azurelinux", "3.0", "kernel", ~w(kernel), ~w(kernel-headers kernel-tools)}
  ]

  test "only the package with the kernel image carries kernel findings" do
    for {namespace, release, source, images, others} <- @kernels, binary <- images ++ others do
      package = %{
        namespace: namespace,
        release: release,
        source_package: source,
        binary_package: binary
      }

      assert {namespace, binary, RpmKernelPackage.support_package?(package)} ==
               {namespace, binary, binary in others}
    end
  end

  test "packages that are not built from the kernel keep their own findings" do
    for source <- ~w(kernel-firmware kernel-livepatch-SLE15-SP6 openssl) do
      refute RpmKernelPackage.support_package?(%{
               namespace: "suse",
               release: "15.6",
               source_package: source,
               binary_package: source <> "-all"
             })
    end
  end
end
