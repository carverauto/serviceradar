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
  @support_package ~r/\Alinux-(?:libc-dev|headers-|modules-|source-|buildinfo-|doc|tools-|cloud-tools-|kbuild-|compiler-|perf|cpupower)/

  @doc "The kernel source a signing source package was made from, or `:error` for any other source."
  @spec signed_from(String.t()) :: {:ok, String.t()} | :error
  def signed_from("linux-signed" <> flavour)
      when flavour == "" or binary_part(flavour, 0, 1) == "-" do
    {:ok, "linux" <> Regex.replace(@signing_architecture, flavour, "")}
  end

  def signed_from(_source_package), do: :error

  @doc "Whether the package is built with the kernel but is not a kernel image."
  @spec support_package?(String.t() | nil, String.t() | nil) :: boolean()
  def support_package?(binary_package, source_package) when is_binary(binary_package) do
    not String.starts_with?(binary_package, "linux-image-") and
      (source_package == "linux" or Regex.match?(@support_package, binary_package))
  end

  def support_package?(_binary_package, _source_package), do: false
end
