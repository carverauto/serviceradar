defmodule ServiceRadar.Camera.RecordingEventClips do
  @moduledoc """
  Query and projection service for per-camera event clips over visual detection
  frames, camera-attributed OCSF events, and playable `RecordingCatalogEntry`
  segments.

  `list_clips/3` projects coalesced event clips (`:person`, `:vehicle`,
  `:animal`, `:package`, `:custom_detection`, `:motion`, `:camera_event`, and
  `:recording` fallback segments) for a camera coverage window. Visual AI
  detection and motion frames coalesce within `8 s` (by default), while camera
  and Vantage SDK OCSF events coalesce by `{source_kind, label_key}` within
  `15 s` (by default). `list_page/3` and `paginate_clips/2` return a bounded
  server-side page (`12` per page by default, capped at `48`) alongside
  full-window mode/category counts, dynamic `label_counts` and `source_counts`
  facets, and lightweight timeline event markers. `category_counts/1` and
  `filter_clips/2` provide in-memory mode (`:all | :smart | :basic`), category,
  confidence, and timeline visibility (`sources`, `muted_sources`,
  `muted_labels`, `min_severity`) counting and filtering.

  Visual detection and motion frames come only from a detection provider passed
  as `loaders.visual_frames_loader/4` (`camera_source_id, stream_profile_id,
  from_us, to_us -> {:ok, frames}`). ServiceRadar ships none: visual detections
  come from the commercial Vantage addon. Camera and custom SDK OCSF events come
  from `loaders.camera_events_loader/3` (`camera_source_id, from_us, to_us ->
  {:ok, events}`). Without either loader, only `:recording` segments over
  playable `RecordingCatalogEntry` blocks are listed.

  Supports both live CNPG execution and `:loaders` injection for `:db_free`
  unit test suites in `serviceradar_core` and `web-ng`.
  """

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Access
  alias ServiceRadar.Camera.RecordingCatalogEntry
  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadar.Camera.Thumbnail
  alias ServiceRadar.Camera.TimelineVisibility
  alias ServiceRadar.EventWriter.AxisEventRule

  require Ash.Query

  @system_actor SystemActor.system(:camera_recording_event_clips)

  @max_window_us 31 * 86_400 * 1_000_000
  @default_limit 100
  @default_per_page 12
  @max_per_page 48
  @default_coalesce_gap_us 8_000_000
  @default_event_coalesce_gap_us 15_000_000
  @default_detection_clip_duration_us 4_000_000

  @smart_categories [:person, :vehicle, :animal, :package, :custom_detection]
  @basic_categories [:motion, :camera_event, :recording]
  @all_categories @smart_categories ++ @basic_categories

  @type category ::
          :person
          | :vehicle
          | :animal
          | :package
          | :custom_detection
          | :motion
          | :camera_event
          | :recording
  @type source_kind :: :visual_ai | :vantage_sdk | :mqtt | :vapix | :plugin | :recording
  @type smart_type :: :smart | :basic
  @type mode_filter :: :all | :smart | :basic
  @type category_filter :: :all | category()

  @doc "All supported clip categories."
  @spec categories() :: [category()]
  def categories, do: @all_categories

  @doc "Categories classified as `:smart` detections."
  @spec smart_categories() :: [category()]
  def smart_categories, do: @smart_categories

  @doc "Categories classified as `:basic` (motion, camera events, or recorded segment fallback)."
  @spec basic_categories() :: [category()]
  def basic_categories, do: @basic_categories

  @doc "Default per-view clip display limit."
  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @doc "Default page size for server-side paginated clip views (2 rows x 6 cards)."
  @spec default_per_page() :: pos_integer()
  def default_per_page, do: @default_per_page

  @doc "Maximum allowed page size for server-side paginated clip views."
  @spec max_per_page() :: pos_integer()
  def max_per_page, do: @max_per_page

  @doc """
  Lists event clips for `camera_source_id` within `[from_us, to_us]`.

  When playable `RecordingCatalogEntry` blocks exist in the window and have no
  detection clips covering them, `:recording` fallback segments (`smart_type: :basic`)
  are included so recording cameras immediately present clickable clips under
  `All` and `Basic`.
  """
  @spec list_clips(String.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def list_clips(camera_source_id, params \\ %{}, opts \\ [])
      when is_binary(camera_source_id) and (is_map(params) or is_list(params)) and is_list(opts) do
    attrs = to_map(params)
    loaders = Keyword.get(opts, :loaders, %{})
    coalesce_gap_us = Keyword.get(opts, :coalesce_gap_us, @default_coalesce_gap_us)

    event_coalesce_gap_us =
      Keyword.get(opts, :event_coalesce_gap_us, @default_event_coalesce_gap_us)

    with {:ok, camera_uuid} <- cast_uuid(camera_source_id, :invalid_camera_source_id),
         :ok <- authorize_optional_caller(opts, camera_uuid),
         {:ok, profile_uuid} <- parse_optional_profile_id(attrs),
         {:ok, from_us, to_us} <- parse_window(attrs),
         {:ok, catalog_entries} <-
           load_playable_catalog_entries(
             camera_uuid,
             profile_uuid,
             from_us,
             to_us,
             fetch_val(attrs, :catalog_blocks),
             loaders
           ),
         {:ok, frames} <-
           load_window_visual_frames(camera_uuid, profile_uuid, from_us, to_us, loaders),
         {:ok, camera_events} <-
           load_window_camera_events(camera_uuid, from_us, to_us, loaders) do
      playable_by_id = Map.new(catalog_entries, &{to_string(entry_id(&1)), &1})

      detection_clips =
        frames
        |> Enum.filter(&frame_belongs_to_playable?(&1, playable_by_id, from_us, to_us))
        |> build_detection_clips(camera_uuid, playable_by_id, coalesce_gap_us)

      camera_event_clips =
        build_camera_event_clips(
          camera_events,
          camera_uuid,
          catalog_entries,
          from_us,
          to_us,
          event_coalesce_gap_us
        )

      covered_entry_ids =
        (detection_clips ++ camera_event_clips)
        |> Enum.map(& &1.catalog_entry_id)
        |> Enum.reject(&is_nil/1)
        |> MapSet.new(&to_string/1)

      fallback_clips =
        catalog_entries
        |> Enum.reject(fn entry ->
          MapSet.member?(covered_entry_ids, to_string(entry_id(entry)))
        end)
        |> Enum.map(&build_recording_segment_clip(&1, camera_uuid))

      clips =
        Enum.sort_by(
          detection_clips ++ camera_event_clips ++ fallback_clips,
          fn clip -> {-clip.start_us, clip.id} end
        )

      {:ok,
       %{
         camera_source_id: camera_uuid,
         from_us: from_us,
         to_us: to_us,
         clips: clips
       }}
    end
  end

  @doc """
  Lists a server-side paginated and filtered slice of event clips for
  `camera_source_id` within `[from_us, to_us]`, together with full-window
  category/mode counts, dynamic `label_counts`/`source_counts` facets, and
  lightweight timeline event markers.

  Supports:
  - `mode`: `:all | :smart | :basic` (or string equivalents, default `:all`)
  - `category`: `:all | category()` (or string equivalents, default `:all`)
  - `min_confidence`: optional confidence threshold (`0.0..1.0` or `0..100`)
  - `sources`: optional CSV or list of allowed source kinds
  - `muted_sources`: optional CSV or list of muted source kinds
  - `muted_labels`: optional CSV or list of muted `label_key` slugs
  - `min_severity`: minimum OCSF `severity_id` (`0` = all, `1..6`)
  - `page`: 1-indexed page number (default `1`, clamped to `1..total_pages`)
  - `per_page`: page size (default `12`, capped at `48`)
  """
  @spec list_page(String.t(), map() | keyword(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def list_page(camera_source_id, params \\ %{}, opts \\ [])
      when is_binary(camera_source_id) and (is_map(params) or is_list(params)) and is_list(opts) do
    attrs = to_map(params)

    with {:ok, result} <- list_clips(camera_source_id, attrs, opts) do
      min_confidence = normalize_min_confidence(fetch_val(attrs, :min_confidence))
      threshold_clips = filter_by_min_confidence(result.clips, min_confidence)
      paged = paginate_clips(threshold_clips, attrs)
      visible_for_markers = apply_visibility_filters(threshold_clips, attrs)

      markers =
        visible_for_markers
        |> Enum.reject(&(&1.category == :recording))
        |> Enum.map(fn clip ->
          %{
            id: clip.id,
            category: clip.category,
            smart_type: clip.smart_type,
            source_kind: Map.get(clip, :source_kind, :visual_ai),
            label: clip.label,
            label_key: Map.get(clip, :label_key) || TimelineVisibility.label_key(clip.label),
            severity_id: Map.get(clip, :severity_id, 1),
            occurrence_count: Map.get(clip, :occurrence_count, 1),
            event_id: Map.get(clip, :event_id),
            bbox: Map.get(clip, :bbox),
            confidence: clip.confidence,
            start_us: clip.start_us,
            end_us: clip.end_us,
            peak_ts_us: clip.peak_ts_us,
            visual_frame_id: clip.visual_frame_id,
            thumbnail_url: clip.thumbnail_url
          }
        end)

      {:ok,
       Map.merge(paged, %{
         camera_source_id: result.camera_source_id,
         from_us: result.from_us,
         to_us: result.to_us,
         markers: markers
       })}
    end
  end

  @doc """
  Computes full mode/category, `label_counts`, and `source_counts` facets,
  applies mode/category/confidence and visibility filters, and returns a single
  bounded page slice of clips.
  """
  @spec paginate_clips([map()], map() | keyword()) :: map()
  def paginate_clips(clips, params \\ %{}) when is_list(clips) do
    attrs = to_map(params)
    min_confidence = normalize_min_confidence(fetch_val(attrs, :min_confidence))
    threshold_clips = filter_by_min_confidence(clips, min_confidence)
    counts = category_counts(threshold_clips)
    label_facets = label_counts(threshold_clips)
    source_facets = source_counts(threshold_clips)
    filtered = filter_clips(threshold_clips, attrs)
    total_count = length(filtered)
    per_page = parse_per_page(fetch_val(attrs, :per_page))
    total_pages = max(div(total_count + per_page - 1, per_page), 1)
    requested_page = parse_page(fetch_val(attrs, :page))
    page = min(requested_page, total_pages)

    page_clips =
      filtered
      |> Enum.drop((page - 1) * per_page)
      |> Enum.take(per_page)

    %{
      clips: page_clips,
      total_count: total_count,
      page: page,
      per_page: per_page,
      total_pages: total_pages,
      counts: counts,
      label_counts: label_facets,
      source_counts: source_facets
    }
  end

  @doc """
  Filters a list of clip maps in-memory by `mode` (`:all | :smart | :basic`),
  `category` (`:all | category()`), optional `min_confidence`, and timeline
  visibility controls (`sources`, `muted_sources`, `muted_labels`,
  `min_severity`).
  """
  @spec filter_clips([map()], map() | keyword()) :: [map()]
  def filter_clips(clips, filters \\ %{}) when is_list(clips) do
    attrs = to_map(filters)
    mode = normalize_mode_value(fetch_val(attrs, :mode))
    category = normalize_category_value(fetch_val(attrs, :category))
    min_confidence = normalize_min_confidence(fetch_val(attrs, :min_confidence))

    clips
    |> apply_visibility_filters(attrs)
    |> Enum.filter(fn clip ->
      mode_matches?(clip, mode) and category_matches?(clip, category) and
        confidence_matches?(clip, min_confidence)
    end)
  end

  @doc """
  Computes clip counts by mode (`:all`, `:smart`, `:basic`) and by each category.
  """
  @spec category_counts([map()]) :: map()
  def category_counts(clips) when is_list(clips) do
    initial = %{
      all: 0,
      smart: 0,
      basic: 0,
      person: 0,
      vehicle: 0,
      animal: 0,
      package: 0,
      custom_detection: 0,
      motion: 0,
      camera_event: 0,
      recording: 0
    }

    Enum.reduce(clips, initial, fn clip, acc ->
      cat = clip[:category]
      smart_type = clip[:smart_type]

      acc = Map.update!(acc, :all, &(&1 + 1))

      acc =
        case smart_type do
          :smart -> Map.update!(acc, :smart, &(&1 + 1))
          :basic -> Map.update!(acc, :basic, &(&1 + 1))
          _ -> acc
        end

      if Map.has_key?(acc, cat) do
        Map.update!(acc, cat, &(&1 + 1))
      else
        acc
      end
    end)
  end

  @doc """
  Computes dynamic per-label facet counts across non-recording clips so the
  timeline filter bar can render mute/unmute chips for any label (including
  custom Vantage SDK detections such as PPE violations).
  """
  @spec label_counts([map()]) :: [map()]
  def label_counts(clips) when is_list(clips) do
    clips
    |> Enum.reject(&(&1[:category] == :recording))
    |> Enum.reduce(%{}, fn clip, acc ->
      key = clip[:label_key] || TimelineVisibility.label_key(clip[:label] || clip[:category])
      label = clip[:label] || category_label(clip[:category])
      source_kind = Map.get(clip, :source_kind, :visual_ai)
      sev = Map.get(clip, :severity_id, 1)

      if key == "" do
        acc
      else
        Map.update(
          acc,
          key,
          %{
            label_key: key,
            label: label,
            source_kind: source_kind,
            category: clip[:category],
            count: 1,
            max_severity_id: sev
          },
          fn existing ->
            %{
              existing
              | count: existing.count + 1,
                max_severity_id: max(existing.max_severity_id, sev)
            }
          end
        )
      end
    end)
    |> Map.values()
    |> Enum.sort_by(fn entry -> {-entry.count, -entry.max_severity_id, entry.label_key} end)
  end

  @doc """
  Computes counts by source kind (`:visual_ai`, `:mqtt`, `:vapix`, `:vantage_sdk`, `:plugin`).
  """
  @spec source_counts([map()]) :: map()
  def source_counts(clips) when is_list(clips) do
    initial = %{visual_ai: 0, mqtt: 0, vapix: 0, vantage_sdk: 0, plugin: 0}

    Enum.reduce(clips, initial, fn clip, acc ->
      kind = Map.get(clip, :source_kind, default_source_kind(clip[:category]))

      if Map.has_key?(acc, kind) do
        Map.update!(acc, kind, &(&1 + 1))
      else
        acc
      end
    end)
  end

  @doc """
  Maps a raw detector `object_class` string to `{category, smart_type}`.
  """
  @spec classify_object_class(String.t() | atom() | nil) :: {category(), smart_type()}
  def classify_object_class(nil), do: {:motion, :basic}

  def classify_object_class(raw) do
    case raw |> to_string() |> String.trim() |> String.downcase() do
      "person" -> {:person, :smart}
      "human" -> {:person, :smart}
      "pedestrian" -> {:person, :smart}
      "vehicle" -> {:vehicle, :smart}
      "car" -> {:vehicle, :smart}
      "truck" -> {:vehicle, :smart}
      "bus" -> {:vehicle, :smart}
      "van" -> {:vehicle, :smart}
      "motorcycle" -> {:vehicle, :smart}
      "bicycle" -> {:vehicle, :smart}
      "animal" -> {:animal, :smart}
      "dog" -> {:animal, :smart}
      "cat" -> {:animal, :smart}
      "bird" -> {:animal, :smart}
      "pet" -> {:animal, :smart}
      "package" -> {:package, :smart}
      "parcel" -> {:package, :smart}
      "box" -> {:package, :smart}
      "motion" -> {:motion, :basic}
      _ -> {:motion, :basic}
    end
  end

  @doc "Returns a human-readable label for a clip category."
  @spec category_label(category()) :: String.t()
  def category_label(:person), do: "Person"
  def category_label(:vehicle), do: "Vehicle"
  def category_label(:animal), do: "Animal"
  def category_label(:package), do: "Package"
  def category_label(:custom_detection), do: "Custom SDK"
  def category_label(:motion), do: "Motion"
  def category_label(:camera_event), do: "Camera Event"
  def category_label(:recording), do: "Recording"
  def category_label(other), do: other |> to_string() |> String.capitalize()

  # ---------------------------------------------------------------------------
  # Private: Data Loading
  # ---------------------------------------------------------------------------

  defp load_playable_catalog_entries(
         camera_uuid,
         profile_uuid,
         from_us,
         to_us,
         preloaded_blocks,
         loaders
       ) do
    if is_list(preloaded_blocks) do
      {:ok, filter_playable_entries(preloaded_blocks, camera_uuid, profile_uuid, from_us, to_us)}
    else
      case Map.get(loaders, :catalog_loader) do
        loader when is_function(loader, 4) ->
          with {:ok, rows} <- loader.(camera_uuid, profile_uuid, from_us, to_us) do
            {:ok, filter_playable_entries(rows, camera_uuid, profile_uuid, from_us, to_us)}
          end

        nil ->
          query =
            RecordingCatalogEntry
            |> Ash.Query.for_read(:read, %{}, actor: @system_actor)
            |> Ash.Query.filter(
              camera_source_id == ^camera_uuid and
                local_state != :quarantined and
                is_nil(quarantine_reason) and
                not is_nil(recording_block_id) and
                not is_nil(timeline_start_us) and
                not is_nil(timeline_end_us) and
                timeline_end_us > ^from_us and
                timeline_start_us < ^to_us
            )
            |> maybe_filter_profile_query(profile_uuid)
            |> Ash.Query.load([:has_thumbnail])
            |> Ash.Query.sort(timeline_start_us: :asc, block_key: :asc)

          with {:ok, rows} <- Ash.read(query, actor: @system_actor) do
            {:ok, filter_playable_entries(rows, camera_uuid, profile_uuid, from_us, to_us)}
          end
      end
    end
  end

  # Detection frames come only from an injected provider; without one there are none.
  defp load_window_visual_frames(camera_uuid, profile_uuid, from_us, to_us, loaders) do
    case Map.get(loaders, :visual_frames_loader) do
      loader when is_function(loader, 4) -> loader.(camera_uuid, profile_uuid, from_us, to_us)
      _ -> {:ok, []}
    end
  end

  defp load_window_camera_events(camera_uuid, from_us, to_us, loaders) do
    case Map.get(loaders, :camera_events_loader) do
      loader when is_function(loader, 3) -> loader.(camera_uuid, from_us, to_us)
      _ -> {:ok, []}
    end
  end

  defp maybe_filter_profile_query(query, nil), do: query

  defp maybe_filter_profile_query(query, profile_uuid) do
    Ash.Query.filter(query, stream_profile_id == ^profile_uuid)
  end

  defp filter_playable_entries(entries, camera_uuid, profile_uuid, from_us, to_us) do
    entries
    |> Enum.filter(fn entry ->
      cam = fetch_val(entry, :camera_source_id)
      prof = fetch_val(entry, :stream_profile_id)
      t_start = fetch_val(entry, :timeline_start_us)
      t_end = fetch_val(entry, :timeline_end_us)

      RecordingCatalogEntry.playable?(entry) and
        to_string(cam || "") == camera_uuid and
        (is_nil(profile_uuid) or to_string(prof || "") == profile_uuid) and
        is_integer(t_start) and is_integer(t_end) and
        t_end > from_us and t_start < to_us
    end)
    |> Enum.sort_by(fn entry ->
      {fetch_val(entry, :timeline_start_us), to_string(entry_id(entry) || "")}
    end)
  end

  defp frame_belongs_to_playable?(frame, playable_by_id, from_us, to_us) do
    ts = fetch_val(frame, :timeline_ts_us)
    cid = to_string(fetch_val(frame, :catalog_entry_id) || "")

    is_integer(ts) and ts >= from_us and ts <= to_us and Map.has_key?(playable_by_id, cid)
  end

  # ---------------------------------------------------------------------------
  # Private: Detection Clip Coalescing & Segment Fallback
  # ---------------------------------------------------------------------------

  defp build_detection_clips(frames, camera_uuid, playable_by_id, coalesce_gap_us) do
    frames
    |> Enum.flat_map(&expand_frame_observations/1)
    |> Enum.sort_by(fn obs -> {obs.catalog_entry_id, obs.category, obs.timeline_ts_us} end)
    |> coalesce_observations(coalesce_gap_us)
    |> Enum.map(fn cluster ->
      entry = Map.get(playable_by_id, to_string(cluster.catalog_entry_id))
      finalize_detection_clip(cluster, camera_uuid, entry)
    end)
  end

  defp expand_frame_observations(frame) do
    detections = List.wrap(fetch_val(frame, :detections))
    scene_suppressed? = fetch_val(frame, :scene_suppressed) == true
    thumbnail_url = frame_thumbnail_url(frame)

    cond do
      detections != [] ->
        detections
        |> Enum.filter(&is_map/1)
        |> Enum.group_by(fn det ->
          {category, _smart_type} = classify_object_class(fetch_val(det, :object_class))
          category
        end)
        |> Enum.map(fn {category, dets} ->
          best =
            Enum.max_by(dets, fn det ->
              conf = fetch_val(det, :confidence)
              if is_number(conf), do: conf * 1.0, else: 0.0
            end)

          {_cat, smart_type} = classify_object_class(fetch_val(best, :object_class))

          colors =
            dets
            |> Enum.flat_map(&List.wrap(fetch_val(&1, :dominant_colors)))
            |> Enum.map(&to_string/1)
            |> Enum.reject(&(&1 == ""))
            |> Enum.uniq()

          %{
            visual_frame_id: fetch_val(frame, :id),
            catalog_entry_id: fetch_val(frame, :catalog_entry_id),
            fragment_sequence: fetch_val(frame, :fragment_sequence),
            timeline_ts_us: fetch_val(frame, :timeline_ts_us),
            category: category,
            smart_type: smart_type,
            object_class: fetch_val(best, :object_class),
            confidence: normalize_confidence(fetch_val(best, :confidence)),
            bbox: fetch_val(best, :bbox),
            dominant_colors: colors,
            thumbnail_url: thumbnail_url
          }
        end)

      not scene_suppressed? ->
        [
          %{
            visual_frame_id: fetch_val(frame, :id),
            catalog_entry_id: fetch_val(frame, :catalog_entry_id),
            fragment_sequence: fetch_val(frame, :fragment_sequence),
            timeline_ts_us: fetch_val(frame, :timeline_ts_us),
            category: :motion,
            smart_type: :basic,
            object_class: "motion",
            confidence: nil,
            bbox: nil,
            dominant_colors: [],
            thumbnail_url: thumbnail_url
          }
        ]

      true ->
        []
    end
  end

  defp coalesce_observations(observations, coalesce_gap_us) do
    observations
    |> Enum.reduce([], fn obs, acc ->
      case acc do
        [current | rest] ->
          same_group? =
            current.catalog_entry_id == obs.catalog_entry_id and
              current.category == obs.category

          within_gap? = obs.timeline_ts_us - current.last_ts_us <= coalesce_gap_us

          if same_group? and within_gap? do
            [merge_observation(current, obs) | rest]
          else
            [start_cluster(obs) | acc]
          end

        [] ->
          [start_cluster(obs)]
      end
    end)
    |> Enum.reverse()
  end

  defp start_cluster(obs) do
    %{
      catalog_entry_id: obs.catalog_entry_id,
      category: obs.category,
      smart_type: obs.smart_type,
      first_ts_us: obs.timeline_ts_us,
      last_ts_us: obs.timeline_ts_us,
      peak_ts_us: obs.timeline_ts_us,
      best_frame_id: obs.visual_frame_id,
      best_fragment_sequence: obs.fragment_sequence,
      best_confidence: obs.confidence,
      best_bbox: obs.bbox,
      object_class: obs.object_class,
      dominant_colors: obs.dominant_colors,
      thumbnail_url: obs.thumbnail_url,
      frame_count: 1
    }
  end

  defp merge_observation(cluster, obs) do
    better_peak? =
      case {cluster.best_confidence, obs.confidence} do
        {nil, c} when is_number(c) -> true
        {cur, c} when is_number(cur) and is_number(c) -> c > cur
        _ -> false
      end

    %{
      cluster
      | last_ts_us: max(cluster.last_ts_us, obs.timeline_ts_us),
        peak_ts_us: if(better_peak?, do: obs.timeline_ts_us, else: cluster.peak_ts_us),
        best_frame_id: if(better_peak?, do: obs.visual_frame_id, else: cluster.best_frame_id),
        best_fragment_sequence:
          if(better_peak?, do: obs.fragment_sequence, else: cluster.best_fragment_sequence),
        best_confidence: if(better_peak?, do: obs.confidence, else: cluster.best_confidence),
        best_bbox: if(better_peak?, do: obs.bbox, else: cluster.best_bbox),
        object_class: if(better_peak?, do: obs.object_class, else: cluster.object_class),
        thumbnail_url:
          if(better_peak?,
            do: obs.thumbnail_url || cluster.thumbnail_url,
            else: cluster.thumbnail_url || obs.thumbnail_url
          ),
        dominant_colors: Enum.uniq(cluster.dominant_colors ++ obs.dominant_colors),
        frame_count: cluster.frame_count + 1
    }
  end

  defp finalize_detection_clip(cluster, camera_uuid, entry) do
    entry_end_us = fetch_val(entry, :timeline_end_us)
    start_us = cluster.first_ts_us

    raw_end_us =
      if cluster.last_ts_us > start_us do
        cluster.last_ts_us + 2_000_000
      else
        start_us + @default_detection_clip_duration_us
      end

    end_us =
      if is_integer(entry_end_us) and entry_end_us > start_us do
        min(raw_end_us, entry_end_us)
      else
        raw_end_us
      end

    duration_seconds = max(round((end_us - start_us) / 1_000_000), 1)
    archive_state = normalize_atom(fetch_val(entry, :archive_state))
    local_state = normalize_atom(fetch_val(entry, :local_state))
    copy_state = if(is_map(entry), do: RecordingTimeline.copy_state(entry), else: :local_only)

    clip_id =
      case cluster.best_frame_id do
        nil -> "evt-#{cluster.catalog_entry_id}-#{cluster.category}-#{start_us}"
        frame_id -> "evt-#{frame_id}-#{cluster.category}"
      end

    %{
      id: clip_id,
      camera_source_id: camera_uuid,
      started_at: DateTime.from_unix!(start_us, :microsecond),
      ended_at: DateTime.from_unix!(end_us, :microsecond),
      start_us: start_us,
      end_us: end_us,
      peak_ts_us: cluster.peak_ts_us,
      duration_seconds: duration_seconds,
      category: cluster.category,
      smart_type: cluster.smart_type,
      source_kind: :visual_ai,
      label: category_label(cluster.category),
      label_key: TimelineVisibility.label_key(category_label(cluster.category)),
      severity_id: 1,
      occurrence_count: cluster.frame_count,
      event_id: nil,
      bbox: cluster.best_bbox,
      confidence: cluster.best_confidence,
      attributes: %{
        dominant_colors: Enum.take(cluster.dominant_colors, 4),
        frame_count: cluster.frame_count,
        object_class: cluster.object_class,
        bbox: cluster.best_bbox
      },
      visual_frame_id: cluster.best_frame_id,
      fragment_sequence: cluster.best_fragment_sequence,
      catalog_entry_id: cluster.catalog_entry_id,
      archive_state: archive_state,
      local_state: local_state,
      copy_state: copy_state,
      thumbnail_url: cluster.thumbnail_url || entry_thumbnail_url(entry, camera_uuid)
    }
  end

  defp build_recording_segment_clip(entry, camera_uuid) do
    eid = entry_id(entry)
    start_us = fetch_val(entry, :timeline_start_us)
    end_us = max(fetch_val(entry, :timeline_end_us), start_us + 1_000_000)
    duration_seconds = max(round((end_us - start_us) / 1_000_000), 1)
    archive_state = normalize_atom(fetch_val(entry, :archive_state))
    local_state = normalize_atom(fetch_val(entry, :local_state))
    copy_state = RecordingTimeline.copy_state(entry)

    %{
      id: "rec-#{eid}",
      camera_source_id: camera_uuid,
      started_at: DateTime.from_unix!(start_us, :microsecond),
      ended_at: DateTime.from_unix!(end_us, :microsecond),
      start_us: start_us,
      end_us: end_us,
      peak_ts_us: start_us,
      duration_seconds: duration_seconds,
      category: :recording,
      smart_type: :basic,
      source_kind: :recording,
      label: category_label(:recording),
      label_key: "recording",
      severity_id: 1,
      occurrence_count: 1,
      event_id: nil,
      bbox: nil,
      confidence: nil,
      attributes: %{
        dominant_colors: [],
        fragment_count: fetch_val(entry, :fragment_count),
        copy_state: copy_state
      },
      visual_frame_id: nil,
      fragment_sequence: nil,
      catalog_entry_id: eid,
      archive_state: archive_state,
      local_state: local_state,
      copy_state: copy_state,
      thumbnail_url: entry_thumbnail_url(entry, camera_uuid)
    }
  end

  # A provider may supply a thumbnail URL per frame; otherwise the clip falls back
  # to its recording block's thumbnail.
  defp frame_thumbnail_url(frame) do
    case fetch_val(frame, :thumbnail_url) do
      url when is_binary(url) and url != "" -> url
      _ -> nil
    end
  end

  defp entry_thumbnail_url(entry, camera_uuid) do
    case fetch_val(entry, :thumbnail_url) do
      url when is_binary(url) and url != "" ->
        url

      _ ->
        eid = entry_id(entry)

        if fetch_val(entry, :has_thumbnail) == true and not is_nil(eid) do
          Thumbnail.block_url(camera_uuid, eid)
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Private: Camera OCSF Events (MQTT, VAPIX, Vantage SDK Custom Detections)
  # ---------------------------------------------------------------------------

  defp build_camera_event_clips(
         events,
         camera_uuid,
         catalog_entries,
         from_us,
         to_us,
         coalesce_gap_us
       )
       when is_list(events) do
    events
    |> Enum.map(&normalize_camera_event(&1, from_us, to_us))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn ev -> {ev.source_kind, ev.label_key, ev.time_us, ev.id} end)
    |> coalesce_camera_events(coalesce_gap_us)
    |> Enum.map(&finalize_camera_event_clip(&1, camera_uuid, catalog_entries))
  end

  defp build_camera_event_clips(_events, _camera_uuid, _catalog_entries, _from_us, _to_us, _gap),
    do: []

  defp normalize_camera_event(event, from_us, to_us) when is_map(event) do
    ts_us = fetch_val(event, :time_us)

    if is_integer(ts_us) and ts_us >= from_us and ts_us <= to_us do
      metadata = map_or_empty(fetch_val(event, :metadata))
      unmapped = map_or_empty(fetch_val(event, :unmapped))
      log_name = to_trimmed_string(fetch_val(event, :log_name))
      log_provider = to_trimmed_string(fetch_val(event, :log_provider))
      source_kind = classify_camera_event_source_kind(log_name, metadata, unmapped)

      {category, smart_type} =
        if(source_kind == :vantage_sdk,
          do: {:custom_detection, :smart},
          else: {:camera_event, :basic}
        )

      label = derive_camera_event_label(event, metadata, unmapped, source_kind)
      label_key = TimelineVisibility.label_key(label)
      detection = map_or_empty(Map.get(unmapped, "detection"))

      confidence =
        normalize_confidence(
          Map.get(metadata, "detection_confidence") || Map.get(detection, "confidence")
        )

      bbox = normalize_bbox(Map.get(detection, "bbox"))
      severity_id = normalize_event_severity_id(fetch_val(event, :severity_id))

      %{
        id: to_trimmed_string(fetch_val(event, :id)) || "evt-#{ts_us}",
        time_us: ts_us,
        source_kind: source_kind,
        category: category,
        smart_type: smart_type,
        label: label,
        label_key: if(label_key == "", do: "camera_event", else: label_key),
        severity_id: severity_id,
        confidence: confidence,
        bbox: bbox,
        log_provider: log_provider,
        log_name: log_name,
        message: to_trimmed_string(fetch_val(event, :message)),
        detection_kind:
          to_trimmed_string(Map.get(metadata, "detection_kind") || Map.get(detection, "kind")),
        detection_attributes: map_or_empty(Map.get(detection, "attributes"))
      }
    end
  end

  defp normalize_camera_event(_event, _from_us, _to_us), do: nil

  defp classify_camera_event_source_kind(log_name, metadata, unmapped) do
    cond do
      log_name == "camera.analysis.detection" or is_binary(Map.get(metadata, "detection_label")) or
          is_map(Map.get(unmapped, "detection")) ->
        :vantage_sdk

      log_name == "mqtt_events" ->
        :mqtt

      log_name == "vapix_events" ->
        :vapix

      true ->
        :plugin
    end
  end

  defp derive_camera_event_label(event, metadata, unmapped, source_kind) do
    detection = map_or_empty(Map.get(unmapped, "detection"))

    candidates = [
      Map.get(metadata, "detection_label"),
      Map.get(detection, "label"),
      humanize_axis_topic(Map.get(metadata, "axis_topic")),
      humanize_event_message(fetch_val(event, :message))
    ]

    Enum.find_value(candidates, fn val ->
      case to_trimmed_string(val) do
        nil -> nil
        trimmed -> trimmed
      end
    end) || if(source_kind == :vantage_sdk, do: "Custom Detection", else: "Camera Event")
  end

  defp humanize_axis_topic(topic) when is_binary(topic) do
    cleaned =
      topic
      |> String.trim()
      |> String.replace(~r/\b(?:tns1|tnsaxis):/i, "")

    case cleaned |> String.split("/", trim: true) |> List.last() do
      nil -> nil
      "" -> nil
      leaf -> leaf |> String.replace("_", " ") |> String.trim()
    end
  end

  defp humanize_axis_topic(_), do: nil

  defp humanize_event_message(message) when is_binary(message) do
    trimmed = String.trim(message)
    axis_topic = AxisEventRule.topic_from_message(trimmed)

    cond do
      trimmed == "" ->
        nil

      axis_topic ->
        humanize_axis_topic(axis_topic)

      String.starts_with?(trimmed, "Camera analysis detection:") ->
        trimmed |> String.replace_prefix("Camera analysis detection:", "") |> String.trim()

      true ->
        String.slice(trimmed, 0, 48)
    end
  end

  defp humanize_event_message(_), do: nil

  defp coalesce_camera_events(events, coalesce_gap_us) do
    events
    |> Enum.reduce([], fn ev, acc ->
      case acc do
        [current | rest]
        when current.source_kind == ev.source_kind and
               current.label_key == ev.label_key and
               ev.time_us - current.last_ts_us <= coalesce_gap_us ->
          [merge_camera_event_cluster(current, ev) | rest]

        _ ->
          [start_camera_event_cluster(ev) | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp start_camera_event_cluster(ev) do
    %{
      source_kind: ev.source_kind,
      category: ev.category,
      smart_type: ev.smart_type,
      label: ev.label,
      label_key: ev.label_key,
      first_ts_us: ev.time_us,
      last_ts_us: ev.time_us,
      peak_ts_us: ev.time_us,
      max_severity_id: ev.severity_id,
      best_confidence: ev.confidence,
      best_bbox: ev.bbox,
      representative_event_id: ev.id,
      log_provider: ev.log_provider,
      log_name: ev.log_name,
      message: ev.message,
      detection_kind: ev.detection_kind,
      detection_attributes: ev.detection_attributes,
      occurrence_count: 1
    }
  end

  defp merge_camera_event_cluster(cluster, ev) do
    better_peak? =
      ev.severity_id > cluster.max_severity_id or
        (ev.severity_id == cluster.max_severity_id and
           is_number(ev.confidence) and
           (is_nil(cluster.best_confidence) or ev.confidence > cluster.best_confidence))

    %{
      cluster
      | last_ts_us: max(cluster.last_ts_us, ev.time_us),
        peak_ts_us: if(better_peak?, do: ev.time_us, else: cluster.peak_ts_us),
        max_severity_id: max(cluster.max_severity_id, ev.severity_id),
        best_confidence:
          if(better_peak?,
            do: ev.confidence || cluster.best_confidence,
            else: cluster.best_confidence || ev.confidence
          ),
        best_bbox:
          if(better_peak?, do: ev.bbox || cluster.best_bbox, else: cluster.best_bbox || ev.bbox),
        representative_event_id:
          if(better_peak?, do: ev.id, else: cluster.representative_event_id),
        message: if(better_peak?, do: ev.message || cluster.message, else: cluster.message),
        occurrence_count: cluster.occurrence_count + 1
    }
  end

  defp finalize_camera_event_clip(cluster, camera_uuid, catalog_entries) do
    entry = find_covering_entry(catalog_entries, cluster.peak_ts_us)
    start_us = cluster.first_ts_us

    raw_end_us =
      max(cluster.last_ts_us + 2_000_000, start_us + @default_detection_clip_duration_us)

    entry_end_us = if(is_map(entry), do: fetch_val(entry, :timeline_end_us))

    end_us =
      if(is_integer(entry_end_us) and entry_end_us > start_us,
        do: min(raw_end_us, entry_end_us),
        else: raw_end_us
      )

    duration_seconds = max(round((end_us - start_us) / 1_000_000), 1)
    eid = if(is_map(entry), do: entry_id(entry))

    %{
      id: "ocsf-#{cluster.representative_event_id}",
      camera_source_id: camera_uuid,
      started_at: DateTime.from_unix!(start_us, :microsecond),
      ended_at: DateTime.from_unix!(end_us, :microsecond),
      start_us: start_us,
      end_us: end_us,
      peak_ts_us: cluster.peak_ts_us,
      duration_seconds: duration_seconds,
      category: cluster.category,
      smart_type: cluster.smart_type,
      source_kind: cluster.source_kind,
      label: cluster.label,
      label_key: cluster.label_key,
      severity_id: cluster.max_severity_id,
      occurrence_count: cluster.occurrence_count,
      event_id: cluster.representative_event_id,
      bbox: cluster.best_bbox,
      confidence: cluster.best_confidence,
      attributes: %{
        dominant_colors: [],
        occurrence_count: cluster.occurrence_count,
        source_kind: cluster.source_kind,
        log_provider: cluster.log_provider,
        log_name: cluster.log_name,
        message: cluster.message,
        detection_kind: cluster.detection_kind,
        detection_attributes: cluster.detection_attributes,
        bbox: cluster.best_bbox
      },
      visual_frame_id: nil,
      fragment_sequence: nil,
      catalog_entry_id: eid,
      archive_state: if(is_map(entry), do: normalize_atom(fetch_val(entry, :archive_state))),
      local_state: if(is_map(entry), do: normalize_atom(fetch_val(entry, :local_state))),
      copy_state: if(is_map(entry), do: RecordingTimeline.copy_state(entry), else: :no_recording),
      thumbnail_url: if(is_map(entry), do: entry_thumbnail_url(entry, camera_uuid))
    }
  end

  defp find_covering_entry(entries, ts_us) when is_list(entries) and is_integer(ts_us) do
    Enum.find(entries, fn entry ->
      t_start = fetch_val(entry, :timeline_start_us)
      t_end = fetch_val(entry, :timeline_end_us)
      is_integer(t_start) and is_integer(t_end) and ts_us >= t_start and ts_us <= t_end
    end)
  end

  defp find_covering_entry(_entries, _ts_us), do: nil

  defp apply_visibility_filters(clips, attrs) do
    allowed_sources = TimelineVisibility.normalize_source_list(fetch_val(attrs, :sources))
    muted_sources = TimelineVisibility.normalize_source_list(fetch_val(attrs, :muted_sources))
    muted_labels = TimelineVisibility.normalize_label_list(fetch_val(attrs, :muted_labels))
    min_severity = TimelineVisibility.normalize_min_severity(fetch_val(attrs, :min_severity))

    Enum.filter(clips, fn clip ->
      if clip[:category] == :recording do
        min_severity == 0
      else
        source_str = to_string(Map.get(clip, :source_kind, default_source_kind(clip[:category])))

        label_k =
          Map.get(clip, :label_key) ||
            TimelineVisibility.label_key(clip[:label] || clip[:category])

        sev = Map.get(clip, :severity_id, 1)

        (allowed_sources == [] or source_str in allowed_sources) and
          source_str not in muted_sources and
          label_k not in muted_labels and
          (min_severity == 0 or sev >= min_severity)
      end
    end)
  end

  defp default_source_kind(:recording), do: :recording
  defp default_source_kind(:custom_detection), do: :vantage_sdk
  defp default_source_kind(:camera_event), do: :plugin
  defp default_source_kind(_), do: :visual_ai

  defp map_or_empty(val) when is_map(val), do: val
  defp map_or_empty(_), do: %{}

  defp normalize_bbox([x1, y1, x2, y2])
       when is_number(x1) and is_number(y1) and is_number(x2) and is_number(y2) do
    [x1 * 1.0, y1 * 1.0, x2 * 1.0, y2 * 1.0]
  end

  defp normalize_bbox(bbox) when is_map(bbox) and map_size(bbox) > 0, do: bbox
  defp normalize_bbox(_), do: nil

  defp normalize_event_severity_id(val) when is_integer(val) and val >= 0 and val <= 6, do: val
  defp normalize_event_severity_id(_), do: 1

  defp to_trimmed_string(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp to_trimmed_string(_), do: nil

  # ---------------------------------------------------------------------------
  # Private: Filtering, Validation & Authorization
  # ---------------------------------------------------------------------------

  defp mode_matches?(_clip, :all), do: true
  defp mode_matches?(clip, :smart), do: clip[:smart_type] == :smart
  defp mode_matches?(clip, :basic), do: clip[:smart_type] == :basic

  defp category_matches?(_clip, :all), do: true
  defp category_matches?(clip, cat), do: clip[:category] == cat

  # An internal caller passes no actor. Any other caller must be allowed this
  # camera's recordings, because everything below reads as the system.
  defp authorize_optional_caller(opts, camera_source_id) do
    if not Keyword.has_key?(opts, :actor) or
         Access.recordings_allowed?(Keyword.get(opts, :actor), camera_source_id),
       do: :ok,
       else: {:error, Forbidden.exception([])}
  end

  defp cast_uuid(val, error_reason) when is_binary(val) do
    case Ecto.UUID.cast(String.trim(val)) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, error_reason}
    end
  end

  defp cast_uuid(_, error_reason), do: {:error, error_reason}

  defp parse_optional_profile_id(attrs) do
    case fetch_val(attrs, :stream_profile_id) do
      val when val in [nil, ""] -> {:ok, nil}
      val -> cast_uuid(val, :invalid_stream_profile_id)
    end
  end

  defp parse_window(attrs) do
    raw_from = fetch_val(attrs, :from_us)
    raw_to = fetch_val(attrs, :to_us)

    with {:ok, from_us} <- parse_non_neg_int(raw_from),
         {:ok, to_us} <- parse_non_neg_int(raw_to),
         true <- to_us > from_us do
      if to_us - from_us <= @max_window_us do
        {:ok, from_us, to_us}
      else
        {:error, :timeline_window_too_large}
      end
    else
      _ -> {:error, :invalid_timeline_window}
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

  defp parse_page(val) do
    case parse_pos_int(val) do
      {:ok, n} -> n
      :error -> 1
    end
  end

  defp parse_per_page(val) do
    case parse_pos_int(val) do
      {:ok, n} -> min(n, @max_per_page)
      :error -> @default_per_page
    end
  end

  defp parse_pos_int(val) when is_integer(val) and val >= 1, do: {:ok, val}

  defp parse_pos_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n >= 1 -> {:ok, n}
      _ -> :error
    end
  end

  defp parse_pos_int(_), do: :error

  defp normalize_mode_value(val) when val in [:smart, "smart"], do: :smart
  defp normalize_mode_value(val) when val in [:basic, "basic"], do: :basic
  defp normalize_mode_value(_), do: :all

  defp normalize_category_value(val) when val in @all_categories, do: val

  defp normalize_category_value(val) when is_binary(val) do
    case String.downcase(String.trim(val)) do
      "person" -> :person
      "vehicle" -> :vehicle
      "animal" -> :animal
      "package" -> :package
      "custom_detection" -> :custom_detection
      "motion" -> :motion
      "camera_event" -> :camera_event
      "recording" -> :recording
      _ -> :all
    end
  end

  defp normalize_category_value(_), do: :all

  defp normalize_confidence(val) when is_number(val) and val >= 0.0 and val <= 1.0 do
    Float.round(val * 1.0, 4)
  end

  defp normalize_confidence(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} when num >= 0.0 and num <= 1.0 -> Float.round(num * 1.0, 4)
      {num, ""} when num > 1.0 and num <= 100.0 -> Float.round(num / 100.0, 4)
      _ -> nil
    end
  end

  defp normalize_confidence(_), do: nil

  defp normalize_min_confidence(nil), do: nil
  defp normalize_min_confidence(""), do: nil

  defp normalize_min_confidence(val) when is_number(val) do
    cond do
      val <= 0 -> nil
      val > 1.0 and val <= 100.0 -> Float.round(val / 100.0, 4)
      val > 0.0 and val <= 1.0 -> Float.round(val * 1.0, 4)
      true -> nil
    end
  end

  defp normalize_min_confidence(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} -> normalize_min_confidence(num)
      _ -> nil
    end
  end

  defp normalize_min_confidence(_), do: nil

  defp filter_by_min_confidence(clips, nil), do: clips

  defp filter_by_min_confidence(clips, min_confidence) do
    Enum.filter(clips, &confidence_matches?(&1, min_confidence))
  end

  defp confidence_matches?(_clip, nil), do: true

  defp confidence_matches?(%{category: :custom_detection, confidence: nil}, _min_confidence),
    do: true

  defp confidence_matches?(%{smart_type: :smart, confidence: conf}, min_confidence)
       when is_number(conf) and is_number(min_confidence) do
    conf >= min_confidence
  end

  defp confidence_matches?(%{smart_type: :smart}, _min_confidence), do: false
  defp confidence_matches?(_basic_clip, _min_confidence), do: true

  defp entry_id(entry) do
    fetch_val(entry, :entry_id) || fetch_val(entry, :id)
  end

  defp normalize_atom(val) when is_atom(val), do: val

  defp normalize_atom(val) when is_binary(val) do
    case val do
      "present" -> :present
      "quarantined" -> :quarantined
      "reclaiming" -> :reclaiming
      "reclaimed" -> :reclaimed
      "missing" -> :missing
      "not_required" -> :not_required
      "awaiting_binding" -> :awaiting_binding
      "pending" -> :pending
      "failed_retryable" -> :failed_retryable
      "failed_terminal" -> :failed_terminal
      "verified" -> :verified
      "deleting" -> :deleting
      "deleted" -> :deleted
      _ -> nil
    end
  end

  defp normalize_atom(_), do: nil

  defp to_map(map) when is_map(map), do: map
  defp to_map(list) when is_list(list), do: Map.new(list)

  defp fetch_val(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp fetch_val(_, _), do: nil
end
