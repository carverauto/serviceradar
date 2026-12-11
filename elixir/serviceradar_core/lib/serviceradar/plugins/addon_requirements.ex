defmodule ServiceRadar.Plugins.AddonRequirements do
  @moduledoc """
  Host requirements an add-on package declares under its manifest `requires`
  map, read the same way wherever core decides which agents can run it: profile
  selection, rollout selection and agent config generation.
  """

  @addon_devices_capability "addon_devices"
  @device_review_key "device_review_required"

  @doc """
  Agent capabilities a package needs that `actual_capabilities` lacks. A
  package needs its declared `agent_capabilities`, plus `addon_devices` when it
  declares devices, because an agent without that capability would run the
  add-on without the grant. `{:error, :invalid_requirements}` when either
  requirement is malformed, so no agent is eligible for the package.
  """
  @spec missing_agent_capabilities(map() | nil, [String.t()]) ::
          {:ok, [String.t()]} | {:error, :invalid_requirements}
  def missing_agent_capabilities(requires, actual_capabilities) do
    case agent_capabilities(requires) do
      {:ok, required} -> {:ok, required -- actual_capabilities}
      :error -> {:error, :invalid_requirements}
    end
  end

  defp agent_capabilities(requires) do
    with {:ok, declared} <- declared_capabilities(requires),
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
  when the value is present but is not a list of unique absolute paths.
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
    if device_paths?(declared), do: {:ok, declared}, else: :error
  end

  defp stored_devices(_value), do: :error

  @doc """
  Whether a release's declared devices stay within those of a previously
  approved package. Approving a release never implies approval of a device the
  approved package did not declare, so an expansion needs explicit review.
  Malformed requirements on either side are never within scope.
  """
  @spec devices_within?(map() | nil, map() | nil) :: boolean()
  def devices_within?(requires, approved_requires) do
    with {:ok, requested} <- devices(requires),
         {:ok, approved} <- devices(approved_requires) do
      MapSet.subset?(MapSet.new(requested), MapSet.new(approved))
    else
      :error -> false
    end
  end

  @doc """
  Source metadata for a rebuild that replaces `replaced` in place under the same
  package ID. Every assignment of that package receives the rebuild without
  passing candidate selection again, so it is flagged for device review when it
  declares a device the replaced revision did not, or when the replaced
  revision was itself flagged and never approved. Otherwise the flag is absent.
  """
  @spec mark_in_place_device_review(map() | nil, map() | nil, map()) :: map()
  def mark_in_place_device_review(metadata, requires, %{} = replaced) do
    metadata = Map.delete(metadata || %{}, @device_review_key)

    carried? =
      Map.get(replaced, :status) != :approved and
        device_review_required?(Map.get(replaced, :source_metadata))

    if carried? or not devices_within?(requires, Map.get(replaced, :requires)) do
      Map.put(metadata, @device_review_key, true)
    else
      metadata
    end
  end

  @doc """
  Whether package source metadata flags an in-place rebuild for device review,
  which only an explicit approval may publish.
  """
  @spec device_review_required?(map() | nil) :: boolean()
  def device_review_required?(%{} = metadata), do: Map.get(metadata, @device_review_key) == true
  def device_review_required?(_metadata), do: false

  @doc """
  Whether `value` is a valid `requires.devices` list, as the manifest schema
  defines it: unique absolute paths.
  """
  @spec device_paths?(term()) :: boolean()
  def device_paths?(value) do
    is_list(value) and Enum.all?(value, &(is_binary(&1) and String.starts_with?(&1, "/"))) and
      Enum.uniq(value) == value
  end

  defp declared_capabilities(requires) when is_map(requires) do
    if Map.has_key?(requires, :agent_capabilities) or
         Map.has_key?(requires, "agent_capabilities") do
      requires |> requires_value(:agent_capabilities) |> capability_list()
    else
      {:ok, []}
    end
  end

  defp declared_capabilities(_requires), do: {:ok, []}

  defp capability_list(list) when is_list(list) do
    if Enum.all?(list, &is_binary/1) do
      {:ok, list |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()}
    else
      :error
    end
  end

  defp capability_list(_value), do: :error

  defp requires_value(requires, key) when is_map(requires) do
    case Map.fetch(requires, key) do
      {:ok, value} -> value
      :error -> Map.get(requires, Atom.to_string(key))
    end
  end
end
