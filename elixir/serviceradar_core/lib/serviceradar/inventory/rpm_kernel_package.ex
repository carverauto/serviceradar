defmodule ServiceRadar.Inventory.RpmKernelPackage do
  @moduledoc """
  Which packages of an rpm distribution contain the Linux kernel image.

  One kernel source builds dozens of packages, and an advisory lists all of
  them. A kernel vulnerability is reported once, on the package with the image.
  That package has the name of its source (`kernel`, `kernel-rt`, SUSE's
  `kernel-default`), except in the Red Hat family since release 8, where
  `kernel` is empty and `kernel-core` has the image.
  """

  # Firmware and live patches have names like a kernel, but their own advisories.
  @kernel_source ~r/\Akernel(?:-(?!firmware|livepatch|srpm-macros).+)?\z/
  # SUSE builds the sources, headers and documentation from separate sources.
  @without_image ~r/\Akernel-(?:source|syms|docs|obs-)/
  @split_image ~r/\Akernel(?:-(?!modules)[a-z0-9]+)*-(?:core|uki-virt)\z/
  @red_hat_family ~w(rhel centos almalinux rocky)

  @doc "Whether the package is built from a kernel source, with or without the image."
  @spec kernel_package?(map()) :: boolean()
  def kernel_package?(%{source_package: source}) when is_binary(source),
    do: Regex.match?(@kernel_source, source)

  def kernel_package?(_package), do: false

  @doc "Whether the package is built with the kernel but does not contain its image."
  @spec support_package?(map()) :: boolean()
  def support_package?(%{binary_package: binary, source_package: source} = package)
      when is_binary(binary) and is_binary(source) do
    cond do
      not kernel_package?(package) -> false
      Regex.match?(@without_image, source) -> true
      split_image?(package) -> not Regex.match?(@split_image, binary)
      true -> binary not in [source, "kernel"]
    end
  end

  def support_package?(_package), do: false

  defp split_image?(%{namespace: namespace, release: release})
       when namespace in @red_hat_family and is_binary(release) do
    match?({major, _minor} when major >= 8, Integer.parse(release))
  end

  defp split_image?(_package), do: false
end
