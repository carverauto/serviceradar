defmodule ServiceRadarWebNGWeb.Api.CameraTimelineController do
  @moduledoc """
  Authenticated timeline coverage, multi-block HLS v7 VOD playlists, bounded
  copy-resolved init/fragment reads, and bounded JPEG clip thumbnails for
  recorded cameras (`D.3`, `D.4`, `design.md` `D1`–`D7`, `spec.md:614-677`).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.Thumbnail
  alias ServiceRadarWebNGWeb.CameraArchiveAccess
  alias ServiceRadarWebNGWeb.CameraTimelineMedia

  def coverage(conn, %{"camera_source_id" => source_id} = params) do
    conn = CameraTimelineMedia.private_media(conn)
    extra_core_opts = Map.get(conn.private, :camera_timeline_core_opts, [])

    with {:ok, scope, source} <-
           CameraArchiveAccess.source(conn.assigns[:current_scope], source_id),
         {:ok, data} <-
           RecordingTimeline.coverage(
             source.id,
             params,
             Keyword.put(extra_core_opts, :scope, scope)
           ) do
      json(conn, %{data: serialize_coverage(data)})
    else
      {:error, reason} -> CameraTimelineMedia.send_error(conn, reason)
    end
  end

  def playlist(conn, %{"camera_source_id" => source_id} = params) do
    conn = CameraTimelineMedia.private_media(conn)

    with {:ok, prepared} <- CameraTimelineMedia.prepare_playlist(conn, source_id, params),
         {:ok, _audit} <- CameraTimelineMedia.record_playlist(conn, prepared) do
      CameraTimelineMedia.send_playlist(conn, prepared.stats.playlist)
    else
      {:error, reason} -> CameraTimelineMedia.send_error(conn, reason)
    end
  end

  def init_object(conn, params), do: read_object(conn, params, :init)
  def fragment(conn, params), do: read_object(conn, params, CameraTimelineMedia.fragment(params["index"]))

  def thumbnail(conn, %{"camera_source_id" => source_id, "kind" => kind, "id" => raw_id}) do
    with {:ok, _scope, source} <-
           CameraArchiveAccess.source(conn.assigns[:current_scope], source_id),
         {:ok, normalized_kind} <- parse_thumbnail_kind(kind),
         {:ok, record_id} <- parse_thumbnail_id(raw_id),
         {:ok, jpeg_bytes} <-
           Thumbnail.fetch_for_camera(source.id, normalized_kind, record_id) do
      conn
      |> put_resp_header("cache-control", "private, max-age=300")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_content_type("image/jpeg", nil)
      |> send_resp(200, jpeg_bytes)
    else
      {:error, reason} ->
        conn
        |> CameraTimelineMedia.private_media()
        |> CameraTimelineMedia.send_error(reason)
    end
  end

  defp read_object(conn, params, selector) do
    conn = CameraTimelineMedia.private_media(conn)

    case CameraTimelineMedia.read_object(conn, params, selector) do
      {:ok, fetched} -> CameraTimelineMedia.send_object(conn, fetched)
      {:error, reason} -> CameraTimelineMedia.send_error(conn, reason)
    end
  end

  defp parse_thumbnail_kind("block"), do: {:ok, :block}
  defp parse_thumbnail_kind(_), do: {:error, :invalid_id}

  defp parse_thumbnail_id(raw_id) when is_binary(raw_id) do
    trimmed =
      if String.ends_with?(raw_id, ".jpg") do
        String.replace_suffix(raw_id, ".jpg", "")
      else
        raw_id
      end

    case Ecto.UUID.cast(trimmed) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_id}
    end
  end

  defp parse_thumbnail_id(_), do: {:error, :invalid_id}

  @doc "The coverage as clients get it."
  def serialize_coverage(data) when is_map(data) do
    %{
      camera_source_id: data.camera_source_id,
      stream_profile_id: data.stream_profile_id,
      from_us: data.from_us,
      to_us: data.to_us,
      bucket_count: data.bucket_count,
      scheduled_continuous?: data.scheduled_continuous?,
      time_basis: to_string(data.time_basis),
      time_uncertainty: to_string(data.time_uncertainty),
      buckets: Enum.map(data.buckets, &serialize_bucket/1),
      blocks: Enum.map(data.blocks, &serialize_block/1),
      gaps: Enum.map(data.gaps, &serialize_gap/1),
      holds: Enum.map(data.holds, &serialize_hold/1),
      reanchors: data.reanchors
    }
  end

  defp serialize_bucket(bucket) do
    %{
      index: bucket.index,
      start_us: bucket.start_us,
      end_us: bucket.end_us,
      state: to_string(bucket.state),
      states: Enum.map(bucket.states, &to_string/1),
      block_count: bucket.block_count,
      gap_count: bucket.gap_count,
      gap_reasons: Enum.map(bucket.gap_reasons, &to_string/1),
      provisional?: bucket.provisional?,
      reanchored?: bucket.reanchored?,
      held?: bucket.held?
    }
  end

  defp serialize_block(block) do
    %{
      id: block.id,
      entry_id: block.entry_id,
      recording_block_id: block.recording_block_id,
      camera_source_id: block.camera_source_id,
      stream_profile_id: block.stream_profile_id,
      storage_id: block.storage_id,
      block_key: block.block_key,
      clock_epoch: block.clock_epoch,
      run_id: block.run_id,
      anchor_id: block.anchor_id,
      timeline_start_us: block.timeline_start_us,
      timeline_end_us: block.timeline_end_us,
      media_start_ns: block.media_start_ns,
      media_end_ns: block.media_end_ns,
      fragment_count: block.fragment_count,
      media_bytes: block.media_bytes,
      local_state: atom_or_nil_string(block.local_state),
      archive_state: atom_or_nil_string(block.archive_state),
      archive_deleted_reason: atom_or_nil_string(block.archive_deleted_reason),
      copy_state: to_string(block.copy_state),
      playable?: block.playable?,
      provisional?: block.provisional?,
      reanchored?: block.reanchored?,
      contiguous_with_previous?: block.contiguous_with_previous?,
      time_basis: to_string(block.time_basis),
      time_uncertainty: to_string(block.time_uncertainty),
      time_uncertainty_us: block.time_uncertainty_us,
      hold_summary: serialize_hold_summary(block.hold_summary)
    }
  end

  defp serialize_hold_summary(summary) when is_map(summary) do
    %{
      pinned_copy: atom_or_nil_string(summary.pinned_copy),
      hold_count: summary.hold_count,
      kinds: Enum.map(summary.kinds, &to_string/1),
      hold_ids: summary.hold_ids,
      archive_missing?: summary.archive_missing?
    }
  end

  defp serialize_gap(gap) do
    %{
      id: gap.id,
      camera_source_id: gap.camera_source_id,
      stream_profile_id: gap.stream_profile_id,
      storage_id: gap.storage_id,
      run_id: gap.run_id,
      clock_epoch: gap.clock_epoch,
      start_us: gap.start_us,
      end_us: gap.end_us,
      effective_end_us: gap.effective_end_us,
      open?: gap.open?,
      media_gap_ns: gap.media_gap_ns,
      reason: atom_or_nil_string(gap.reason),
      detail_class: gap.detail_class,
      time_basis: to_string(gap.time_basis),
      time_uncertainty: to_string(gap.time_uncertainty)
    }
  end

  defp serialize_hold(hold) do
    %{
      id: hold.id,
      camera_source_id: hold.camera_source_id,
      stream_profile_id: hold.stream_profile_id,
      start_us: hold.start_us,
      end_us: hold.end_us,
      kind: atom_or_nil_string(hold.kind),
      state: atom_or_nil_string(hold.state),
      reason: hold.reason,
      created_by_id: hold.created_by_id,
      accepted_at: hold.accepted_at,
      released_by_id: hold.released_by_id,
      released_at: hold.released_at,
      release_reason: hold.release_reason,
      unavailable_blocks: hold.unavailable_blocks,
      pinned_copy: atom_or_nil_string(hold.pinned_copy),
      archive_missing?: hold.archive_missing?
    }
  end

  defp atom_or_nil_string(nil), do: nil
  defp atom_or_nil_string(val), do: to_string(val)
end
