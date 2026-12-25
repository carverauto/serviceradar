defmodule ServiceRadar.EventWriter.PluginCameraReference do
  @moduledoc """
  Resolves a plugin's reference to a camera, `<vendor>:camera:<vendor camera id>`,
  through the camera's inventory source.

  Camera inventory names the device of every camera a plugin reports in
  `camera_sources`, where a vendor and its camera id are unique. It does so whether
  or not the device carries an `integration_id`.
  """

  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.Device

  require Ash.Query

  @doc """
  The active devices of `partition` that these references name, as
  `%{reference => device uid}`. Any other reference is absent.
  """
  @spec lookup(String.t(), [String.t()], term()) :: %{String.t() => String.t()}
  def lookup(partition, refs, actor) do
    refs
    |> Enum.flat_map(&parse/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {vendor, camera_ids} -> sources(vendor, camera_ids, actor) end)
    |> keep_active(partition, actor)
  end

  defp parse(ref) do
    case String.split(ref, ":", parts: 3) do
      [vendor, "camera", camera_id] when camera_id != "" -> [{vendor, camera_id}]
      _other -> []
    end
  end

  defp sources(vendor, camera_ids, actor) do
    Source
    |> Ash.Query.filter(vendor == ^vendor and vendor_camera_id in ^camera_ids)
    |> Ash.read!(actor: actor)
    |> Enum.map(&{"#{vendor}:camera:#{&1.vendor_camera_id}", &1.device_uid})
  end

  defp keep_active([], _partition, _actor), do: %{}

  defp keep_active(named, partition, actor) do
    uids = named |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    active =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: false})
      |> Ash.Query.filter(uid in ^uids and partition == ^partition)
      # `Device :read` is paginated; a plain read returns a page struct, not a list.
      |> Ash.stream!(actor: actor)
      |> MapSet.new(& &1.uid)

    for {ref, uid} <- named, MapSet.member?(active, uid), into: %{}, do: {ref, uid}
  end
end
