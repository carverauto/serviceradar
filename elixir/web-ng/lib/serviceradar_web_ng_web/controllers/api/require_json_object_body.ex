defmodule ServiceRadarWebNGWeb.Api.RequireJsonObjectBody do
  @moduledoc """
  Rejects a JSON request body that is not an object.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  def init(opts), do: opts

  def call(%Plug.Conn{body_params: %{"_json" => _}} = conn, _opts) do
    conn
    |> put_status(:bad_request)
    |> json(%{"error" => "invalid_request", "message" => "Request body must be a JSON object"})
    |> halt()
  end

  def call(conn, _opts), do: conn
end
