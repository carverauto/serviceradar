defmodule ServiceRadarWebNGWeb.Api.CameraSnapshotController do
  @moduledoc """
  The still image a client shows for a camera it is not playing live
  (`ServiceRadar.Camera.Poster`).

  A viewer needs what opening the camera's live relay needs:
  `devices.cameras.view` and read access to the camera. A recording thumbnail is
  used only for a viewer who also holds `devices.cameras.recordings.view`.

  `200` is the JPEG, with `x-camera-captured-at` (ISO 8601) and
  `x-camera-image-source`. A camera with no still answers `404` with
  `snapshot_not_available`, its availability status and a `reason`, for the
  client to show in place of an image. The reason is `pending` while the camera
  is being asked, and `retry-after` says when asking again can help.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Camera.Poster
  alias ServiceRadar.Camera.Source
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.CameraLifecycleView

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  plug(:put_json_format)

  @view_permission "devices.cameras.view"
  @recordings_permission "devices.cameras.recordings.view"

  def show(conn, %{"camera_source_id" => camera_source_id}) do
    scope = conn.assigns[:current_scope]

    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-content-type-options", "nosniff")

    with :ok <- authorize(scope),
         {:ok, id} <- cast_id(camera_source_id),
         {:ok, source} <- read_source(id, scope) do
      opts =
        conn.private
        |> Map.get(:camera_poster_opts, [])
        |> Keyword.put(:recordings?, RBAC.can?(scope, @recordings_permission))

      source |> Poster.fetch(opts) |> respond(conn, source)
    else
      {:error, :invalid_id} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: "camera_source_id must be a valid UUID"})

      {:error, _reason} = error ->
        error
    end
  end

  defp respond({:ok, still}, conn, _source) do
    conn
    |> put_resp_header("x-camera-captured-at", DateTime.to_iso8601(still.captured_at))
    |> put_resp_header("x-camera-image-source", Atom.to_string(still.source))
    |> put_resp_content_type("image/jpeg", nil)
    |> send_resp(200, still.image)
  end

  defp respond({:none, reason}, conn, source) do
    conn
    |> put_resp_header("retry-after", if(reason == "pending", do: "5", else: "60"))
    |> put_status(:not_found)
    |> json(%{
      error: "snapshot_not_available",
      reason: reason,
      availability_status: CameraLifecycleView.availability_status(source, source.availability_status)
    })
  end

  defp respond({:error, :camera_retired}, conn, _source) do
    conn
    |> put_status(:conflict)
    |> json(%{error: "camera_retired", message: "This camera was removed, so it has no snapshot."})
  end

  defp respond({:error, _reason}, conn, _source) do
    conn |> put_status(:service_unavailable) |> json(%{error: "snapshot_unavailable"})
  end

  defp put_json_format(conn, _opts), do: put_format(conn, "json")

  defp authorize(%Scope{user: user} = scope) when not is_nil(user) do
    if RBAC.can?(scope, @view_permission), do: :ok, else: {:error, :forbidden}
  end

  defp authorize(_scope), do: {:error, :unauthorized}

  # `:by_id` includes retired cameras, so a removed camera is told apart from an
  # unknown one, as relay open does.
  defp read_source(id, scope) do
    Source
    |> Ash.Query.for_read(:by_id, %{id: id})
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, nil} -> {:error, :not_found}
      result -> result
    end
  end

  defp cast_id(value) do
    with :error <- Ecto.UUID.cast(value), do: {:error, :invalid_id}
  end
end
