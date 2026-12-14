defmodule ServiceRadar.Inventory.DebKernelPackage do
  @moduledoc """
  How Debian and Ubuntu package the Linux kernel, where it differs from other
  source packages.

  Both distributions build the kernel from a source such as `linux` or
  `linux-hwe-7.0`, then sign the image in a second source package such as
  `linux-signed`, `linux-signed-hwe-7.0` or `linux-signed-amd64`. An installed
  image names the signing source, while security data names the kernel source.

  The kernel source also builds packages that contain no running kernel code,
  such as `linux-libc-dev` and `linux-headers-*`. A kernel vulnerability is
  reported once, on the image.
  """

  # Debian ends the signing source with the architecture it signs.
  @signing_architecture ~r/-(?:amd64|arm64|i386)\z/

  # A kernel source is `linux`, or `linux-` and a kernel version or flavour.
  # Flavours are listed because other sources, such as `linux-firmware` and
  # `linux-restricted-modules`, start the same way but build no kernel image.
  @kernel_source ~r/\Alinux(?:-(?:\d+\.\d+|allwinner|aws|azure|bluefield|fips|gcp|gke|gkeop|hwe|ibm|intel|kvm|laptop|lowlatency|lts|nvidia|oem|oracle|raspi2?|realtime|riscv|starfive|xilinx)(?:-.+)?)?\z/

  @doc "The kernel source a signing source package was made from, or `:error` for any other source."
  @spec signed_from(String.t()) :: {:ok, String.t()} | :error
  def signed_from("linux-signed" <> flavour)
      when flavour == "" or binary_part(flavour, 0, 1) == "-" do
    {:ok, "linux" <> Regex.replace(@signing_architecture, flavour, "")}
  end

  def signed_from(_source_package), do: :error

  @doc "Whether the source package builds a kernel image."
  @spec kernel_source?(String.t() | nil) :: boolean()
  def kernel_source?(source_package),
    do: is_binary(source_package) and Regex.match?(@kernel_source, source_package)

  @doc "Whether the package is built with the kernel but is not a kernel image."
  @spec support_package?(String.t() | nil, String.t() | nil) :: boolean()
  def support_package?(binary_package, source_package)
      when is_binary(binary_package) and is_binary(source_package) do
    kernel_source?(source_package) and
      not String.starts_with?(binary_package, "linux-image-")
  end

  def support_package?(_binary_package, _source_package), do: false
end
