defmodule ServiceRadarWebNGWeb.CameraLive.LiveMetadataOverlays do
  @moduledoc """
  Extracts and manages transient live stream-metadata overlay labels (such as
  POS transaction events) received over `ServiceRadar.Events.PubSub` for an
  active live camera stream.
  """

  @max_items 4
  @max_label_bytes 128
  @ttl_ms 8_000

  @type overlay :: %{id: String.t(), label: String.t()}

  @doc "Default display lifetime (in milliseconds) for a live overlay pill."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc """
  Extracts matching live stream-metadata overlay pills for `camera_source_id`
  from a batch of `ServiceRadar.Events.PubSub.event_summary/1` row maps.
  """
  @spec extract_for_camera([map()], String.t() | nil) :: [overlay()]
  def extract_for_camera(rows, camera_source_id)
      when is_list(rows) and is_binary(camera_source_id) and camera_source_id != "" do
    rows
    |> Enum.filter(&matches_camera?(&1, camera_source_id))
    |> Enum.flat_map(&to_overlay/1)
  end

  def extract_for_camera(_rows, _camera_source_id), do: []

  @doc """
  Prepends newly arrived overlays, deduplicating by `id` and capping to
  `max_items` visible pills.
  """
  @spec merge([overlay()], [overlay()], pos_integer()) :: [overlay()]
  def merge(existing, incoming, max_items \\ @max_items)
      when is_list(existing) and is_list(incoming) and is_integer(max_items) and max_items > 0 do
    incoming
    |> Enum.reverse(existing)
    |> Enum.uniq_by(& &1.id)
    |> Enum.take(max_items)
  end

  @doc "Removes an expired overlay pill by `id`."
  @spec expire([overlay()], String.t()) :: [overlay()]
  def expire(existing, id) when is_list(existing) and is_binary(id) do
    Enum.reject(existing, &(&1.id == id))
  end

  def expire(existing, _id) when is_list(existing), do: existing

  defp matches_camera?(row, camera_source_id) when is_map(row) do
    device_uid = get_in(row, ["device", "uid"])
    metadata = Map.get(row, "metadata") || %{}
    meta_cam = if is_map(metadata), do: Map.get(metadata, "camera_source_id")
    meta_cams = if is_map(metadata), do: List.wrap(Map.get(metadata, "camera_source_ids")), else: []

    device_uid == camera_source_id or meta_cam == camera_source_id or camera_source_id in meta_cams
  end

  defp matches_camera?(_row, _camera_source_id), do: false

  defp to_overlay(row) when is_map(row) do
    id = Map.get(row, "id")
    metadata = Map.get(row, "metadata") || %{}
    timed_label = if is_map(metadata), do: trim_or_nil(Map.get(metadata, "timed_label"))

    label =
      cond do
        is_binary(timed_label) ->
          timed_label

        Map.get(row, "log_provider") == "vantage_pos" ->
          trim_or_nil(Map.get(row, "activity_name")) || trim_or_nil(Map.get(row, "message"))

        true ->
          nil
      end

    if is_binary(id) and id != "" and is_binary(label) do
      [%{id: id, label: truncate_bytes(label, @max_label_bytes)}]
    else
      []
    end
  end

  defp trim_or_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_or_nil(_), do: nil

  defp truncate_bytes(str, max) when byte_size(str) <= max, do: str

  defp truncate_bytes(str, max) do
    str
    |> String.graphemes()
    |> Enum.reduce_while("", fn g, acc ->
      candidate = acc <> g
      if byte_size(candidate) <= max - 1, do: {:cont, candidate}, else: {:halt, acc <> "…"}
    end)
  end
end
