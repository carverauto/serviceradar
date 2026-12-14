defmodule ServiceRadar.Inventory.ProxmoxKernelPackage do
  @moduledoc """
  The Ubuntu kernel that a Proxmox VE kernel is built from.

  Proxmox VE runs on Debian with a kernel that it builds from Ubuntu's source,
  and publishes no security data for it. Canonical publishes the data of the
  source, by the Ubuntu release the kernel was made for. The agent reads the
  version of the source from the package's changelog; the release follows from
  the first two numbers of that version.

  Canonical stops updating the data of a release when its support ends. For a
  Proxmox VE kernel of such a release, problems found later are not reported.
  """

  @releases %{
    "4.15" => "bionic",
    "5.0" => "disco",
    "5.3" => "eoan",
    "5.4" => "focal",
    "5.11" => "hirsute",
    "5.13" => "impish",
    "5.15" => "jammy",
    "5.19" => "kinetic",
    "6.2" => "lunar",
    "6.5" => "mantic",
    "6.8" => "noble",
    "6.11" => "oracular",
    "6.14" => "plucky",
    "6.17" => "questing",
    "7.0" => "resolute"
  }

  @doc "The Ubuntu release and the version of its `linux` source, or `:error`."
  @spec built_from(String.t() | nil) :: {:ok, String.t(), String.t()} | :error
  def built_from(version) when is_binary(version) do
    with [series] <- Regex.run(~r/\A\d+\.\d+/, version),
         {:ok, release} <- Map.fetch(@releases, series) do
      {:ok, release, version}
    else
      _unknown -> :error
    end
  end

  def built_from(_version), do: :error
end
