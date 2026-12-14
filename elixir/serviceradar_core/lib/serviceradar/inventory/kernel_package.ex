defmodule ServiceRadar.Inventory.KernelPackage do
  @moduledoc """
  Which packages are built with the Linux kernel but do not contain its image.

  A kernel vulnerability is reported once, on the image, and not again on the
  headers, modules and tools that come from the same source.
  """

  alias ServiceRadar.Inventory.ApkKernelPackage
  alias ServiceRadar.Inventory.DebKernelPackage
  alias ServiceRadar.Inventory.RpmKernelPackage

  @doc "Whether `package`, an identity of `EndpointPackageIdentity`, is such a package."
  @spec support_package?(map()) :: boolean()
  def support_package?(%{package_type: "rpm"} = package),
    do: RpmKernelPackage.support_package?(package)

  def support_package?(%{package_type: "apk"} = package),
    do: ApkKernelPackage.support_package?(package)

  def support_package?(package),
    do: DebKernelPackage.support_package?(package.binary_package, package.source_package)
end
