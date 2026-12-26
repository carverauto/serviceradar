defmodule ServiceRadarWebNGWeb.Api.RequireJsonObjectBody do
  @moduledoc """
  Rejects a JSON request body that is not an object.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  def init(opts), do: opts

  def call(%Plug.Conn{body_params: %{"_json" => _}} = conn, _opts), do: reject(conn)

  def call(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn, _opts) do
    case Plug.Conn.get_req_header(conn, "content-type") do
      [] -> conn
      _other -> reject(conn)
    end
  end

  def call(%Plug.Conn{body_params: body} = conn, _opts) when not is_map(body), do: reject(conn)

  def call(conn, _opts), do: conn

  defp reject(conn) do
    conn
    |> put_status(:bad_request)
    |> json(%{"error" => "invalid_request", "message" => "Request body must be a JSON object"})
    |> halt()
  end
end
