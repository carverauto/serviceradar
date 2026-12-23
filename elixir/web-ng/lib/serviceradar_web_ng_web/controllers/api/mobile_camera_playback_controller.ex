defmodule ServiceRadarWebNGWeb.Api.MobileCameraPlaybackController do
  @moduledoc """
  Recorded video for the mobile apps' players: `create/2` gives a signed-in app a
  playlist address, and the player reads the playlist and its blocks with the
  ticket in that address (`ServiceRadarWebNGWeb.CameraMediaTicket`).
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Error.Forbidden
  alias ServiceRadarWebNG.CameraTimelinePlaylist
  alias ServiceRadarWebNGWeb.Api.MobileErrors
  alias ServiceRadarWebNGWeb.Auth.NarrowScopes
  alias ServiceRadarWebNGWeb.CameraMediaTicket
  alias ServiceRadarWebNGWeb.CameraTimelineMedia

  # Prepares the playlist without sending it, so that the app learns here, with a
  # named error, that a window has nothing to play. The access audit is written when
  # the player fetches the playlist.
  def create(conn, %{"camera_source_id" => source_id} = params) do
    conn = CameraTimelineMedia.private_media(conn)

    with {:ok, grant_id} <- mobile_sign_in(conn),
         window = Map.take(params, ["from_us", "to_us", "stream_profile_id"]),
         {:ok, %{scope: scope, window: window}} <- CameraTimelineMedia.prepare_playlist(conn, source_id, window),
         {:ok, ticket, expires_at} <- CameraMediaTicket.issue(scope.user, grant_id, window) do
      conn |> put_status(:created) |> json(playback_json(window, ticket, expires_at))
    else
      {:error, :no_mobile_sign_in} -> MobileErrors.forbidden(conn, "Only the mobile apps can request playback")
      {:error, reason} -> CameraTimelineMedia.send_error(conn, reason)
    end
  end

  def playlist(conn, _params) do
    %{camera_media_window: window, camera_media_token: ticket} = conn.assigns
    conn = ignore_range(conn)

    with {:ok, prepared} <- CameraTimelineMedia.prepare_playlist(conn, window.camera_source_id, window),
         {:ok, _audit} <- CameraTimelineMedia.record_playlist(conn, prepared) do
      CameraTimelineMedia.send_playlist(conn, CameraTimelinePlaylist.put_media_token(prepared.stats.playlist, ticket))
    else
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def init_object(conn, params), do: read_object(conn, params, :init)
  def fragment(conn, params), do: read_object(conn, params, CameraTimelineMedia.fragment(params["index"]))

  @doc "The answer that starts playback."
  def playback_json(window, ticket, expires_at) do
    path = ~p"/api/mobile/v1/media/cameras/#{window.camera_source_id}/playlist.m3u8?#{%{media_token: ticket}}"
    %{data: %{playlist_path: path, expires_at: expires_at, from_us: window.from_us, to_us: window.to_us}}
  end

  defp read_object(conn, params, selector) do
    conn = ignore_range(conn)

    case CameraTimelineMedia.read_object(conn, params, selector, within: conn.assigns.camera_media_window) do
      {:ok, fetched} -> CameraTimelineMedia.send_object(conn, fetched)
      {:error, reason} -> refuse(conn, reason)
    end
  end

  # A cookie session or another client's token has no mobile sign-in to tie a ticket to.
  defp mobile_sign_in(conn) do
    grant_id = conn.assigns[:oauth_grant_id]

    if is_binary(grant_id) and "mobile" in NarrowScopes.parse(conn.assigns[:oauth_token_scope]),
      do: {:ok, grant_id},
      else: {:error, :no_mobile_sign_in}
  end

  # The phones' players ask for ranges when they resume a download. Ignoring the header
  # is valid HTTP: the answer is the whole object, which is small and always verified whole.
  defp ignore_range(conn), do: delete_req_header(conn, "range")

  # What the ticket no longer allows looks like any other refused ticket.
  defp refuse(conn, reason)
       when reason in [:outside_window, :unauthorized, :permission_revoked, :recording_block_not_found],
       do: CameraTimelineMedia.send_error(conn, :media_ticket_refused)

  defp refuse(conn, %Forbidden{}), do: CameraTimelineMedia.send_error(conn, :media_ticket_refused)
  defp refuse(conn, reason), do: CameraTimelineMedia.send_error(conn, reason)
end
