defmodule ServiceRadar.Inventory.KernelPackage do
  @moduledoc """
  Which packages are built from the Linux kernel, and which of them do not
  contain its image.

  A kernel vulnerability is reported once, on the image, and not again on the
  headers, modules and tools that come from the same source.

  Every function takes an identity of `EndpointPackageIdentity`. Its
  `:kernel_release` is set when the agent found the image in the package. For
  any other package the names decide.
  """

  alias ServiceRadar.Inventory.ApkKernelPackage
  alias ServiceRadar.Inventory.DebKernelPackage
  alias ServiceRadar.Inventory.RpmKernelPackage

  @doc "Whether the package is built from a kernel source, with or without the image."
  @spec kernel_package?(map()) :: boolean()
  def kernel_package?(%{kernel_release: release}) when is_binary(release), do: true

  def kernel_package?(%{package_type: "rpm"} = package),
    do: RpmKernelPackage.kernel_package?(package)

  def kernel_package?(%{package_type: "apk"} = package),
    do: ApkKernelPackage.kernel_package?(package)

  def kernel_package?(package), do: DebKernelPackage.kernel_source?(package.source_package)

  @doc "Whether the package is built from a kernel source but does not contain the image."
  @spec support_package?(map()) :: boolean()
  def support_package?(%{kernel_release: release}) when is_binary(release), do: false

  def support_package?(%{package_type: "rpm"} = package),
    do: RpmKernelPackage.support_package?(package)

  def support_package?(%{package_type: "apk"} = package),
    do: ApkKernelPackage.support_package?(package)

  def support_package?(package),
    do: DebKernelPackage.support_package?(package.binary_package, package.source_package)
end
