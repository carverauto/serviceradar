defmodule ServiceRadarWebNGWeb.Api.RequireJsonObjectBody do
  @moduledoc """
  Enforces an `application/json` media type and a JSON object
  request body, storing the validated object map in `conn.assigns[:json_body]`.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  alias ServiceRadarWebNGWeb.Api.RawBodyReader

  def init(opts), do: opts

  @doc "Returns the JSON object body validated by this plug."
  @spec json_body(Plug.Conn.t()) :: map()
  def json_body(%Plug.Conn{assigns: %{json_body: %{} = body}}), do: body

  def call(conn, _opts) do
    with :ok <- require_json_content_type(conn),
         :ok <- require_body_present(conn),
         {:ok, body} <- validate_object_body(conn.body_params) do
      assign(conn, :json_body, body)
    else
      {:error, :unsupported_media_type} ->
        reject(conn, :unsupported_media_type, "unsupported_media_type", "Content-Type must be application/json")

      {:error, :invalid_request} ->
        reject(conn, :bad_request, "invalid_request", "Request body must be a JSON object")
    end
  end

  defp require_json_content_type(conn) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [header | _] ->
        case Plug.Conn.Utils.media_type(header) do
          {:ok, "application", "json", _params} ->
            :ok

          _ ->
            {:error, :unsupported_media_type}
        end

      [] ->
        {:error, :unsupported_media_type}
    end
  end

  defp require_body_present(conn) do
    if RawBodyReader.body_bytes_read(conn) == 0, do: {:error, :invalid_request}, else: :ok
  end

  defp validate_object_body(%Plug.Conn.Unfetched{}), do: {:error, :invalid_request}
  defp validate_object_body(%{"_json" => _}), do: {:error, :invalid_request}
  defp validate_object_body(%{} = body), do: {:ok, body}
  defp validate_object_body(_), do: {:error, :invalid_request}

  defp reject(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
    |> halt()
  end
end
