defmodule ServiceRadarWebNGWeb.CameraTimelineMedia do
  @moduledoc """
  Serves a camera's recorded media: the playlist of a window and the blocks it
  lists, with the read limits, integrity checks, access audit and error answers.

  Shared by the web timeline (`Api.CameraTimelineController`) and the mobile apps'
  playback (`Api.MobileCameraPlaybackController`). Both put the caller in
  `conn.assigns.current_scope`; every call checks that caller's current recording
  access to the camera.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias Ash.Error.Forbidden
  alias ServiceRadar.Camera.RecordingTimeline
  alias ServiceRadarWebNG.CameraTimelineAdmission
  alias ServiceRadarWebNG.CameraTimelinePlaylist
  alias ServiceRadarWebNG.CameraTimelineReader
  alias ServiceRadarWebNGWeb.CameraArchiveAccess

  @request_deadline_ms 12_000

  @type prepared :: %{scope: term(), window: map(), stats: CameraTimelinePlaylist.render_stats()}

  @doc "Renders the playlist of a window, without the access audit of `record_playlist/2`."
  @spec prepare_playlist(Plug.Conn.t(), String.t(), map()) :: {:ok, prepared()} | {:error, term()}
  def prepare_playlist(conn, source_id, params) do
    with {:ok, scope, source} <- CameraArchiveAccess.source(conn.assigns[:current_scope], source_id),
         true <- get_req_header(conn, "range") == [] || {:error, :invalid_range_header},
         core_opts = Keyword.put(core_opts(conn, scope), :record_audit?, false),
         {:ok, window} <- RecordingTimeline.issue_playlist_window(source.id, params, core_opts),
         {:ok, stats} <- CameraTimelinePlaylist.render_with_stats(window, source_mode: window.source_mode) do
      {:ok, %{scope: scope, window: window, stats: stats}}
    end
  end

  @doc "Records that the caller got this playlist. Send it only after this succeeds."
  @spec record_playlist(Plug.Conn.t(), prepared()) :: {:ok, term()} | {:error, term()}
  def record_playlist(conn, %{scope: scope, window: window, stats: stats}) do
    RecordingTimeline.record_playlist_audit(
      %{
        camera_source_id: window.camera_source_id,
        stream_profile_id: window.stream_profile_id,
        window_start_us: window.from_us,
        window_end_us: window.to_us,
        source_mode: window.source_mode,
        time_basis: window.time_basis,
        segment_count: stats.segment_count,
        details: %{
          "entry_count" => length(window.entries),
          "discontinuity_count" => stats.discontinuity_count,
          "map_count" => stats.map_count
        }
      },
      core_opts(conn, scope)
    )
  end

  def send_playlist(conn, playlist) do
    conn
    |> put_resp_content_type("application/vnd.apple.mpegurl", nil)
    |> send_resp(200, playlist)
  end

  @doc "The selector of a fragment for `read_object/3`, from its path parameter."
  def fragment(index) do
    case decimal(index, 0, 4_095) do
      {:ok, index} -> {:fragment, index}
      _ -> :invalid
    end
  end

  @doc """
  Reads one initialization object or fragment of a block.

  `:within` limits the read to the blocks of one window (see
  `RecordingTimeline.resolve_read_plans/5`).
  """
  @spec read_object(Plug.Conn.t(), map(), :init | {:fragment, non_neg_integer()} | :invalid, keyword()) ::
          {:ok, CameraTimelineReader.read_result()} | {:error, term()}
  def read_object(conn, %{"camera_source_id" => source_id, "entry_id" => entry_id} = params, selector, opts \\ []) do
    request_deadline_ms = System.monotonic_time(:millisecond) + @request_deadline_ms
    admission_opts = Map.get(conn.private, :camera_timeline_admission, [])

    with {:ok, scope, source} <- CameraArchiveAccess.source(conn.assigns[:current_scope], source_id),
         true <- (selector != :invalid and get_req_header(conn, "range") == []) || {:error, :invalid_id},
         {:ok, source_mode} <- parse_source_mode(params["source"]) do
      core_opts = core_opts(conn, scope)

      reader_opts = [
        readers: Map.get(conn.private, :camera_timeline_readers),
        core_opts: core_opts,
        request_deadline_ms: request_deadline_ms
      ]

      CameraTimelineAdmission.with_slot(scope.user.id, source.id, admission_opts, fn ->
        with {:ok, plans} <-
               RecordingTimeline.resolve_read_plans(
                 source.id,
                 entry_id,
                 selector,
                 source_mode,
                 Keyword.merge(core_opts, opts)
               ),
             {:ok, fetched} <- CameraTimelineReader.execute_plans(plans, source_mode, reader_opts),
             {:ok, _refreshed_scope, refreshed_source} <- CameraArchiveAccess.source(scope, source.id),
             true <-
               (refreshed_source.id == source.id and
                  System.monotonic_time(:millisecond) < request_deadline_ms) ||
                 {:error, :reader_unavailable} do
          {:ok, fetched}
        end
      end)
    end
  end

  def send_object(conn, %{bytes: bytes, copy_header: copy_header}) do
    conn
    |> put_resp_header("x-recording-copy", copy_header)
    |> put_resp_content_type("video/mp4", nil)
    |> send_resp(200, bytes)
  end

  @doc "Keeps recordings out of shared caches."
  def private_media(conn) do
    conn
    |> put_resp_header("cache-control", "private, no-store")
    |> put_resp_header("x-content-type-options", "nosniff")
  end

  @doc "The answer to a refused or failed timeline request."
  def send_error(conn, :playback_capacity_exhausted) do
    conn
    |> put_resp_header("retry-after", "1")
    |> error(:service_unavailable, "playback_capacity_exhausted")
  end

  def send_error(conn, :unauthorized), do: error(conn, :unauthorized, "unauthorized")
  def send_error(conn, :forbidden), do: error(conn, :forbidden, "forbidden")
  def send_error(conn, :permission_revoked), do: error(conn, :forbidden, "forbidden")
  def send_error(conn, %Forbidden{}), do: error(conn, :forbidden, "forbidden")
  def send_error(conn, :media_ticket_refused), do: error(conn, :forbidden, "media_ticket_refused")

  def send_error(conn, reason)
      when reason in [
             :invalid_id,
             :invalid_camera_source_id,
             :invalid_entry_id,
             :invalid_stream_profile_id,
             :invalid_bucket_count,
             :invalid_source_mode,
             :invalid_selector,
             :invalid_range_header,
             :invalid_timeline_window,
             :invalid_playlist_window
           ], do: error(conn, :bad_request, "invalid_request")

  def send_error(conn, :thumbnail_not_found), do: error(conn, :not_found, "thumbnail_not_found")

  def send_error(conn, reason) when reason in [:recording_block_not_found, :catalog_entry_not_found, :fragment_not_found],
    do: error(conn, :not_found, "recording_not_found")

  def send_error(conn, :recording_integrity_failed), do: error(conn, :conflict, "recording_integrity_failed")

  # No archive reader is installed; this is a lasting configuration state, not a retry.
  def send_error(conn, :archive_reader_not_installed), do: error(conn, :conflict, "archive_playback_not_available")

  def send_error(conn, reason)
      when reason in [
             :recording_unavailable,
             :archive_unavailable,
             :archive_key_family_mismatch,
             :archive_receipt_mismatch
           ], do: error(conn, :conflict, "recording_unavailable")

  def send_error(conn, reason) when reason in [:invalid_recording_range, :recording_range_too_large],
    do: error(conn, 416, "recording_range_not_satisfiable")

  def send_error(conn, reason)
      when reason in [
             :invalid_recording_window,
             :recording_window_too_large,
             :timeline_window_too_large,
             :playlist_window_too_large
           ], do: error(conn, 416, "recording_window_not_satisfiable")

  def send_error(conn, _reason), do: error(conn, :service_unavailable, "recording_read_unavailable")

  defp error(conn, status, code), do: conn |> put_status(status) |> json(%{error: code})

  defp core_opts(conn, scope), do: conn.private |> Map.get(:camera_timeline_core_opts, []) |> Keyword.put(:scope, scope)

  defp parse_source_mode(val) when val in [nil, "", "auto"], do: {:ok, :auto}
  defp parse_source_mode("local"), do: {:ok, :local}
  defp parse_source_mode("archive"), do: {:ok, :archive}
  defp parse_source_mode(_), do: {:error, :invalid_source_mode}

  defp decimal(value, minimum, maximum) when is_binary(value) and byte_size(value) in 1..4 do
    case Integer.parse(value) do
      {integer, ""} when integer >= minimum and integer <= maximum ->
        if Integer.to_string(integer) == value, do: {:ok, integer}, else: {:error, :invalid_id}

      _ ->
        {:error, :invalid_id}
    end
  end

  defp decimal(_, _, _), do: {:error, :invalid_id}
end
