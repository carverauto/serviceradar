defmodule ServiceRadarWebNGWeb.Plugs.RequireCameraMediaTicket do
  @moduledoc """
  Authenticates a phone's video player by the `media_token` query parameter alone.

  Sessions, API keys and bearer tokens are not read. Every ticket that is not good
  for the camera in the path gets the same answer. The ticket is taken out of the
  connection here, so nothing that later logs the request can record it.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.CameraMediaTicket
  alias ServiceRadarWebNGWeb.CameraTimelineMedia

  @parameter "media_token"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn = conn |> fetch_query_params() |> CameraTimelineMedia.private_media()
    {ticket, conn} = take_ticket(conn)

    case CameraMediaTicket.verify(ticket, conn.path_params["camera_source_id"]) do
      {:ok, user, window} ->
        conn
        |> assign(:current_scope, Scope.for_user(user))
        |> assign(:camera_media_token, ticket)
        |> assign(:camera_media_window, window)

      {:error, :refused} ->
        conn |> CameraTimelineMedia.send_error(:media_ticket_refused) |> halt()

      {:error, :unavailable} ->
        conn |> CameraTimelineMedia.send_error(:reader_unavailable) |> halt()
    end
  end

  defp take_ticket(conn) do
    {ticket, query_params} = Map.pop(conn.query_params, @parameter)

    {ticket,
     %{
       conn
       | query_params: query_params,
         query_string: Plug.Conn.Query.encode(query_params),
         params: Map.delete(conn.params, @parameter)
     }}
  end
end
