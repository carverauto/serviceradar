defmodule ServiceRadar.Inventory.ApkKernelPackage do
  @moduledoc """
  Which packages of Alpine are built from the Linux kernel, and which of them do
  not contain its image.

  One kernel source builds an image per flavour, such as `linux-lts` and
  `linux-virt`, and the headers and documentation of each. A kernel vulnerability
  is reported once per image.
  """

  # Flavours are listed because other sources, such as `linux-pam` and
  # `linux-firmware`, start the same way but build no kernel image.
  @kernel_source ~r/\Alinux-(?:asahi|edge|elm|grsec|gru|hardened|jh7110|lts|octeon|openpax|rpi\d*|stable|starfive|vanilla)\z/
  @without_image ~r/-(?:dbg|dev|doc)\z/
  # Built from the kernel's source code, as packages of their own.
  @separate_sources ~w(linux-headers linux-tools)

  @doc "Whether the package is built from a kernel source, with or without the image."
  @spec kernel_package?(map()) :: boolean()
  def kernel_package?(%{source_package: source}) when is_binary(source),
    do: source in @separate_sources or Regex.match?(@kernel_source, source)

  def kernel_package?(_package), do: false

  @doc "Whether the package is built with the kernel but does not contain its image."
  @spec support_package?(map()) :: boolean()
  def support_package?(%{source_package: source}) when source in @separate_sources, do: true

  def support_package?(%{binary_package: binary, source_package: source})
      when is_binary(binary) and is_binary(source),
      do: Regex.match?(@kernel_source, source) and Regex.match?(@without_image, binary)

  def support_package?(_package), do: false
end
