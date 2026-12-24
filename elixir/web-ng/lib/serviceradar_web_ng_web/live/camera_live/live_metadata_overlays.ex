defmodule ServiceRadarWebNGWeb.CameraLive.LiveMetadataOverlays do
  @moduledoc """
  Extracts and manages transient live stream-metadata overlay labels (such as
  POS transaction events) received over `ServiceRadar.Events.PubSub` for an
  active live camera stream.
  """

  @max_items 2
  @max_label_bytes 128
  @ttl_ms 5_000
  @max_event_age_ms 15_000
  @max_future_skew_ms 15_000
  @batch_window_ms 4_000
  @seen_ttl_ms 120_000
  @max_seen_ids 128

  @type overlay :: %{id: String.t(), label: String.t()}
  @type seen_ids :: %{optional(String.t()) => integer()}

  @doc "Default display lifetime (in milliseconds) for a live overlay pill."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @doc """
  Extracts fresh, unseen live stream-metadata overlay pills for `camera_source_id`
  from a batch of `ServiceRadar.Events.PubSub.event_summary/1` row maps.

  Backfilled or retroactively segment-linked events older than #{@max_event_age_ms}ms
  (or older than #{@batch_window_ms}ms behind the newest event in the same batch)
  are excluded so historical POS events do not pile up on the live stream.
  """
  @spec extract_for_camera([map()], String.t() | nil, keyword()) :: [overlay()]
  def extract_for_camera(rows, camera_source_id, opts \\ [])

  def extract_for_camera(rows, camera_source_id, opts)
      when is_list(rows) and is_binary(camera_source_id) and camera_source_id != "" do
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    seen_ids = Keyword.get(opts, :seen_ids, %{})
    max_age_ms = Keyword.get(opts, :max_age_ms, @max_event_age_ms)
    batch_window_ms = Keyword.get(opts, :batch_window_ms, @batch_window_ms)

    candidates =
      rows
      |> Enum.filter(&matches_camera?(&1, camera_source_id))
      |> Enum.flat_map(&to_candidate/1)
      |> Enum.reject(&already_seen?(&1.id, seen_ids, now_ms))
      |> Enum.filter(&fresh_event?(&1.time_ms, now_ms, max_age_ms))

    candidates
    |> filter_batch_window(batch_window_ms)
    |> Enum.map(&%{id: &1.id, label: &1.label})
  end

  def extract_for_camera(_rows, _camera_source_id, _opts), do: []

  @doc """
  Records overlay IDs as recently seen and prunes expired entries so
  retroactively re-emitted rows with the same ID do not flash a second time.
  """
  @spec record_seen(seen_ids(), [overlay()], integer()) :: seen_ids()
  def record_seen(seen_ids, items, now_ms \\ System.system_time(:millisecond))
      when is_map(seen_ids) and is_list(items) and is_integer(now_ms) do
    cutoff = now_ms - @seen_ttl_ms

    updated =
      seen_ids
      |> Enum.filter(fn {_id, ts} -> is_integer(ts) and ts >= cutoff end)
      |> Map.new()

    merged =
      Enum.reduce(items, updated, fn
        %{id: id}, acc when is_binary(id) and id != "" -> Map.put(acc, id, now_ms)
        _, acc -> acc
      end)

    if map_size(merged) > @max_seen_ids do
      merged
      |> Enum.sort_by(fn {_id, ts} -> ts end, :desc)
      |> Enum.take(@max_seen_ids)
      |> Map.new()
    else
      merged
    end
  end

  @doc """
  Prepends newly arrived overlays, deduplicating by `id` and normalized label
  and capping to `max_items` visible pills.
  """
  @spec merge([overlay()], [overlay()], pos_integer()) :: [overlay()]
  def merge(existing, incoming, max_items \\ @max_items)
      when is_list(existing) and is_list(incoming) and is_integer(max_items) and max_items > 0 do
    incoming
    |> Enum.reverse(existing)
    |> Enum.uniq_by(& &1.id)
    |> Enum.uniq_by(&normalize_label(&1.label))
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

  defp to_candidate(row) when is_map(row) do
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
      [
        %{
          id: id,
          label: truncate_bytes(label, @max_label_bytes),
          time_ms: parse_time_ms(Map.get(row, "time"))
        }
      ]
    else
      []
    end
  end

  defp already_seen?(id, seen_ids, now_ms) when is_map(seen_ids) do
    case Map.get(seen_ids, id) do
      ts when is_integer(ts) -> now_ms - ts <= @seen_ttl_ms
      _ -> false
    end
  end

  defp already_seen?(_id, _seen_ids, _now_ms), do: false

  defp fresh_event?(nil, _now_ms, _max_age_ms), do: true

  defp fresh_event?(time_ms, now_ms, max_age_ms) when is_integer(time_ms) do
    age_ms = now_ms - time_ms
    age_ms >= -@max_future_skew_ms and age_ms <= max_age_ms
  end

  defp filter_batch_window([], _window_ms), do: []

  defp filter_batch_window(candidates, window_ms) do
    timed = Enum.filter(candidates, &is_integer(&1.time_ms))

    case timed do
      [] ->
        candidates

      _ ->
        newest_ms = timed |> Enum.map(& &1.time_ms) |> Enum.max()

        candidates
        |> Enum.filter(fn
          %{time_ms: nil} -> true
          %{time_ms: ts} -> newest_ms - ts <= window_ms
        end)
        |> Enum.sort_by(&(&1.time_ms || newest_ms), :asc)
    end
  end

  defp parse_time_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  defp parse_time_ms(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_time_ms(value) when is_integer(value) do
    cond do
      value > 1_000_000_000_000_000 -> div(value, 1_000)
      value > 1_000_000_000_000 -> value
      value > 1_000_000_000 -> value * 1_000
      true -> nil
    end
  end

  defp parse_time_ms(_), do: nil

  defp normalize_label(label) when is_binary(label), do: label |> String.trim() |> String.downcase()
  defp normalize_label(_), do: ""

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
