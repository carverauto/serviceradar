defmodule ServiceRadarWebNGWeb.Api.CameraTimelineController do
  @moduledoc """
  Authenticated timeline coverage, multi-block HLS v7 VOD playlists, bounded
  copy-resolved init/fragment reads, and bounded JPEG clip thumbnails for
  recorded cameras (`D.3`, `D.4`, `design.md` `D1`–`D7`, `spec.md:614-677`).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Camera.RecordingEventClips
  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.Thumbnail
  alias ServiceRadar.Camera.TimelineEventLoader
  alias ServiceRadarWebNG.Vantage.Client, as: VantageClient
  alias ServiceRadarWebNGWeb.CameraArchiveAccess
  alias ServiceRadarWebNGWeb.CameraSemanticSearch
  alias ServiceRadarWebNGWeb.CameraTimelineMedia

  @max_overlay_window_us 31 * 86_400 * 1_000_000
  @clip_param_keys ~w(from_us to_us stream_profile_id mode category min_confidence sources muted_sources muted_labels min_severity page per_page)
  @vantage_unavailable_reasons [
    :vantage_unavailable,
    :search_embedder_unavailable,
    :embedder_unavailable,
    :embedder_timeout,
    :nats_unavailable
  ]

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

  def clips(conn, %{"camera_source_id" => source_id} = params) do
    conn = CameraTimelineMedia.private_media(conn)
    extra_opts = Map.get(conn.private, :camera_timeline_clips_opts, [])

    with {:ok, scope, source} <- resolve_source(conn, source_id, extra_opts),
         {:ok, actor} <- fetch_actor(scope),
         clip_params = normalize_clips_params(params),
         loaders = resolve_clip_loaders(source, extra_opts),
         core_opts = build_clips_core_opts(actor, loaders, extra_opts),
         {:ok, data} <- RecordingEventClips.list_page(source.id, clip_params, core_opts) do
      json(conn, %{data: serialize_clips_page(data)})
    else
      {:error, reason} -> CameraTimelineMedia.send_error(conn, reason)
    end
  end

  def overlays(conn, %{"camera_source_id" => source_id} = params) do
    conn = CameraTimelineMedia.private_media(conn)
    extra_opts = Map.get(conn.private, :camera_timeline_overlay_opts, [])
    overlay_opts = Keyword.delete(extra_opts, :source_fn)

    with {:ok, scope, source} <- resolve_source(conn, source_id, extra_opts),
         {:ok, from_us, to_us} <- parse_overlay_window(params),
         {:ok, stream_profile_id} <- parse_optional_uuid(params["stream_profile_id"], :invalid_stream_profile_id),
         {:ok, highlight_frame_id} <- parse_optional_uuid(params["highlight_frame_id"], :invalid_id) do
      query = %{
        from_us: from_us,
        to_us: to_us,
        stream_profile_id: stream_profile_id,
        highlight_frame_id: highlight_frame_id,
        min_confidence: normalize_min_confidence(params["min_confidence"])
      }

      case fetch_overlay_detections(scope, source.id, query, overlay_opts) do
        {:ok, vantage_available?, detections} ->
          json(conn, %{
            data: %{
              camera_source_id: source.id,
              from_us: from_us,
              to_us: to_us,
              vantage_available: vantage_available?,
              detections: detections
            }
          })

        {:error, reason} ->
          CameraTimelineMedia.send_error(conn, reason)
      end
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

  defp resolve_source(conn, source_id, opts) do
    case Keyword.get(opts, :source_fn) do
      fun when is_function(fun, 2) -> fun.(conn.assigns[:current_scope], source_id)
      _ -> CameraArchiveAccess.source(conn.assigns[:current_scope], source_id)
    end
  end

  defp fetch_actor(scope) do
    case Ash.Scope.ToOpts.get_actor(scope) do
      {:ok, actor} -> {:ok, actor}
      _ -> {:error, :unauthorized}
    end
  end

  defp normalize_clips_params(params) do
    params
    |> Map.take(@clip_param_keys)
    |> maybe_alias_window_param("from_us", params["from"])
    |> maybe_alias_window_param("to_us", params["to"])
  end

  defp maybe_alias_window_param(map, target_key, fallback) do
    case Map.get(map, target_key) do
      val when val in [nil, ""] ->
        if fallback in [nil, ""], do: map, else: Map.put(map, target_key, fallback)

      _ ->
        map
    end
  end

  defp resolve_clip_loaders(source, extra_opts) do
    case Keyword.fetch(extra_opts, :loaders) do
      {:ok, loaders} when is_map(loaders) ->
        loaders

      _ ->
        device_uid = Map.get(source, :device_uid)

        base = %{
          camera_events_loader: fn cam_uuid, from_us, to_us ->
            TimelineEventLoader.load_window(cam_uuid, from_us, to_us, device_uid: device_uid)
          end
        }

        if Keyword.get_lazy(extra_opts, :vantage_enabled, &VantageClient.enabled?/0) == true do
          Map.put(base, :visual_frames_loader, &default_load_visual_frames/4)
        else
          base
        end
    end
  end

  defp default_load_visual_frames(cam_uuid, profile_uuid, from_us, to_us) do
    case VantageClient.visual_frames(%{
           camera_source_id: cam_uuid,
           stream_profile_id: profile_uuid,
           from_us: from_us,
           to_us: to_us
         }) do
      {:ok, frames} -> {:ok, frames}
      {:error, _reason} -> {:ok, []}
    end
  end

  defp build_clips_core_opts(actor, loaders, extra_opts) do
    extra_opts
    |> Keyword.take([:coalesce_gap_us, :event_coalesce_gap_us])
    |> Keyword.merge(actor: actor, loaders: loaders)
  end

  defp serialize_clips_page(data) when is_map(data) do
    %{
      camera_source_id: data.camera_source_id,
      from_us: data.from_us,
      to_us: data.to_us,
      page: data.page,
      per_page: data.per_page,
      total_count: data.total_count,
      total_pages: data.total_pages,
      counts: data.counts,
      source_counts: data.source_counts,
      label_counts: Enum.map(data.label_counts, &serialize_label_count/1),
      clips: Enum.map(data.clips, &serialize_clip/1),
      markers: Enum.map(data.markers, &serialize_marker/1)
    }
  end

  defp serialize_label_count(entry) do
    %{
      label_key: entry.label_key,
      label: entry.label,
      source_kind: atom_or_nil_string(Map.get(entry, :source_kind)),
      category: atom_or_nil_string(Map.get(entry, :category)),
      count: entry.count,
      max_severity_id: entry.max_severity_id
    }
  end

  defp serialize_clip(clip) do
    %{
      id: clip.id,
      camera_source_id: clip.camera_source_id,
      started_at: clip.started_at,
      ended_at: clip.ended_at,
      start_us: clip.start_us,
      end_us: clip.end_us,
      peak_ts_us: clip.peak_ts_us,
      duration_seconds: clip.duration_seconds,
      category: atom_or_nil_string(clip.category),
      smart_type: atom_or_nil_string(clip.smart_type),
      source_kind: atom_or_nil_string(Map.get(clip, :source_kind)),
      label: clip.label,
      label_key: Map.get(clip, :label_key),
      severity_id: Map.get(clip, :severity_id),
      occurrence_count: Map.get(clip, :occurrence_count),
      event_id: Map.get(clip, :event_id),
      bbox: Map.get(clip, :bbox),
      confidence: clip.confidence,
      attributes: serialize_clip_attributes(Map.get(clip, :attributes)),
      visual_frame_id: clip.visual_frame_id,
      fragment_sequence: clip.fragment_sequence,
      catalog_entry_id: clip.catalog_entry_id,
      archive_state: atom_or_nil_string(clip.archive_state),
      local_state: atom_or_nil_string(clip.local_state),
      copy_state: atom_or_nil_string(clip.copy_state),
      thumbnail_url: clip.thumbnail_url
    }
  end

  defp serialize_clip_attributes(attrs) when is_map(attrs) do
    Map.new(attrs, fn {key, value} ->
      json_value = if is_atom(value) and not is_boolean(value) and not is_nil(value), do: to_string(value), else: value
      {to_string(key), json_value}
    end)
  end

  defp serialize_clip_attributes(_), do: %{}

  defp serialize_marker(marker) do
    %{
      id: marker.id,
      category: atom_or_nil_string(marker.category),
      smart_type: atom_or_nil_string(marker.smart_type),
      source_kind: atom_or_nil_string(Map.get(marker, :source_kind)),
      label: marker.label,
      label_key: Map.get(marker, :label_key),
      severity_id: Map.get(marker, :severity_id),
      occurrence_count: Map.get(marker, :occurrence_count),
      event_id: Map.get(marker, :event_id),
      bbox: Map.get(marker, :bbox),
      confidence: marker.confidence,
      start_us: marker.start_us,
      end_us: marker.end_us,
      peak_ts_us: marker.peak_ts_us,
      visual_frame_id: marker.visual_frame_id,
      thumbnail_url: marker.thumbnail_url
    }
  end

  defp parse_overlay_window(params) do
    raw_from = non_blank_param(params, "from_us", "from")
    raw_to = non_blank_param(params, "to_us", "to")

    with {:ok, from_us} <- parse_non_neg_int(raw_from),
         {:ok, to_us} <- parse_non_neg_int(raw_to),
         true <- to_us > from_us and to_us - from_us <= @max_overlay_window_us do
      {:ok, from_us, to_us}
    else
      _ -> {:error, :invalid_timeline_window}
    end
  end

  defp non_blank_param(params, primary_key, fallback_key) do
    case Map.get(params, primary_key) do
      val when val in [nil, ""] -> Map.get(params, fallback_key)
      val -> val
    end
  end

  defp parse_non_neg_int(val) when is_integer(val) and val >= 0, do: {:ok, val}

  defp parse_non_neg_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_non_neg_int(_), do: :error

  defp parse_optional_uuid(val, _error_reason) when val in [nil, ""], do: {:ok, nil}

  defp parse_optional_uuid(val, error_reason) when is_binary(val) do
    case Ecto.UUID.cast(String.trim(val)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, error_reason}
    end
  end

  defp parse_optional_uuid(_, error_reason), do: {:error, error_reason}

  defp normalize_min_confidence(nil), do: 0.0
  defp normalize_min_confidence(""), do: 0.0

  defp normalize_min_confidence(val) when is_number(val) do
    cond do
      val <= 0 -> 0.0
      val > 1.0 and val <= 100.0 -> Float.round(val / 100.0, 4)
      val > 0.0 and val <= 1.0 -> Float.round(val * 1.0, 4)
      true -> 0.0
    end
  end

  defp normalize_min_confidence(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} -> normalize_min_confidence(num)
      _ -> 0.0
    end
  end

  defp normalize_min_confidence(_), do: 0.0

  defp fetch_overlay_detections(scope, source_id, query, overlay_opts) do
    case CameraSemanticSearch.list_window_overlays(
           scope,
           source_id,
           query.from_us,
           query.to_us,
           query.stream_profile_id,
           overlay_opts
         ) do
      {:ok, raw_window} ->
        window_dets = normalize_overlay_detections(raw_window)

        with {:ok, highlight_dets} <-
               maybe_fetch_highlight_overlay(
                 scope,
                 source_id,
                 query.highlight_frame_id,
                 window_dets,
                 overlay_opts
               ) do
          detections =
            (highlight_dets ++ window_dets)
            |> Enum.uniq_by(&{&1.visual_frame_id, &1.timeline_ts_us, &1.bbox, &1.object_class})
            |> Enum.filter(&(&1.score >= query.min_confidence))

          {:ok, true, detections}
        end

      {:error, reason} when reason in @vantage_unavailable_reasons ->
        {:ok, false, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_fetch_highlight_overlay(_scope, _source_id, nil, _window_dets, _overlay_opts), do: {:ok, []}

  defp maybe_fetch_highlight_overlay(scope, source_id, highlight_frame_id, window_dets, overlay_opts) do
    already_present? = Enum.any?(window_dets, &(to_string(&1.visual_frame_id || "") == highlight_frame_id))

    if already_present? do
      {:ok, []}
    else
      case CameraSemanticSearch.get_frame_overlay(scope, source_id, highlight_frame_id, overlay_opts) do
        {:ok, raw_highlight} -> {:ok, normalize_overlay_detections(raw_highlight)}
        {:error, reason} when reason in @vantage_unavailable_reasons -> {:ok, []}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp normalize_overlay_detections(list) when is_list(list) do
    list
    |> Enum.map(&normalize_overlay_detection/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_overlay_detections(_), do: []

  defp normalize_overlay_detection(det) when is_map(det) do
    bbox =
      normalize_overlay_bbox(overlay_val(det, :bbox) || overlay_val(det, :bbox_norm) || det)

    if is_list(bbox) do
      raw_score =
        overlay_val(det, :score) ||
          overlay_val(det, :detector_confidence) ||
          overlay_val(det, :confidence) ||
          0.0

      score = if is_number(raw_score), do: Float.round(raw_score * 1.0, 4), else: 0.0

      dominant_colors =
        det
        |> overlay_val(:dominant_colors)
        |> List.wrap()
        |> Enum.map(&to_string/1)
        |> Enum.reject(&(&1 == ""))

      %{
        visual_frame_id: overlay_val(det, :visual_frame_id),
        timeline_ts_us: overlay_val(det, :timeline_ts_us),
        start_us: overlay_val(det, :start_us),
        end_us: overlay_val(det, :end_us),
        bbox: bbox,
        object_class: to_string(overlay_val(det, :object_class) || "subject"),
        score: score,
        dominant_colors: dominant_colors,
        time_basis: to_string(overlay_val(det, :time_basis) || "received")
      }
    end
  end

  defp normalize_overlay_detection(_), do: nil

  defp normalize_overlay_bbox([x1, y1, x2, y2])
       when is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) do
    [x1 * 1.0, y1 * 1.0, x2 * 1.0, y2 * 1.0]
  end

  defp normalize_overlay_bbox(%{} = map) do
    x1 = overlay_val(map, :x1) || overlay_val(map, :bbox_x1)
    y1 = overlay_val(map, :y1) || overlay_val(map, :bbox_y1)
    x2 = overlay_val(map, :x2) || overlay_val(map, :bbox_x2)
    y2 = overlay_val(map, :y2) || overlay_val(map, :bbox_y2)
    x = overlay_val(map, :x)
    y = overlay_val(map, :y)
    w = overlay_val(map, :w)
    h = overlay_val(map, :h)

    cond do
      is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) ->
        [x1 * 1.0, y1 * 1.0, x2 * 1.0, y2 * 1.0]

      is_number(x) and is_number(y) and is_number(w) and is_number(h) ->
        [x * 1.0, y * 1.0, (x + w) * 1.0, (y + h) * 1.0]

      true ->
        nil
    end
  end

  defp normalize_overlay_bbox(_), do: nil

  defp overlay_val(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
