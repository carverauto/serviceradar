defmodule ServiceRadar.Plugins.AddonRequirements do
  @moduledoc """
  Host requirements an add-on package declares under its manifest `requires`
  map, read the same way wherever core decides which agents can run it: profile
  selection, rollout selection and agent config generation.
  """

  @addon_devices_capability "addon_devices"

  @doc """
  Agent capabilities a package needs: the declared `agent_capabilities`, plus
  `addon_devices` when it declares devices, because an agent without that
  capability would run the add-on without the grant. `:error` when either
  requirement is malformed, so no agent is eligible for the package.
  """
  @spec agent_capabilities(map() | nil) :: {:ok, [String.t()]} | :error
  def agent_capabilities(requires) do
    with {:ok, declared} <-
           requires |> requires_value(:agent_capabilities) |> declared_capabilities(),
         {:ok, devices} <- devices(requires) do
      case devices do
        [] -> {:ok, declared}
        _ -> {:ok, Enum.uniq(declared ++ [@addon_devices_capability])}
      end
    end
  end

  @doc """
  Host devices declared under `requires.devices`, which the agent grants to a
  systemd unit against its own allowlist. Wholly blank entries are dropped;
  every other path is kept verbatim so the agent matches it exactly. `:error`
  when the value is present but is not a list of absolute paths.
  """
  @spec devices(map() | nil) :: {:ok, [String.t()]} | :error
  def devices(requires) when is_map(requires) do
    if Map.has_key?(requires, :devices) or Map.has_key?(requires, "devices") do
      requires |> requires_value(:devices) |> stored_devices()
    else
      {:ok, []}
    end
  end

  def devices(_requires), do: {:ok, []}

  defp stored_devices(list) when is_list(list) do
    declared = Enum.reject(list, &(is_binary(&1) and String.trim(&1) == ""))

    if Enum.all?(declared, &(is_binary(&1) and String.starts_with?(&1, "/"))),
      do: {:ok, declared},
      else: :error
  end

  defp stored_devices(_value), do: :error

  defp declared_capabilities(nil), do: {:ok, []}

  defp declared_capabilities(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1) do
      {:ok, list |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()}
    else
      :error
    end
  end

  defp declared_capabilities(_value), do: :error

  defp requires_value(requires, key) when is_map(requires) do
    case Map.fetch(requires, key) do
      {:ok, value} -> value
      :error -> Map.get(requires, Atom.to_string(key))
    end
  end

  defp requires_value(_requires, _key), do: nil
end
