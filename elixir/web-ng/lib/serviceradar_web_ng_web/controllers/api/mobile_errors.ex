defmodule ServiceRadarWebNGWeb.Api.MobileErrors do
  @moduledoc "The error answers of the mobile apps' endpoints."

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  def invalid(conn, message), do: send_error(conn, 400, "invalid_request", message)

  def forbidden(conn, message), do: send_error(conn, 403, "forbidden", message)

  @doc "Also for what the user may not see, so the answer never says that it exists."
  def not_found(conn), do: send_error(conn, 404, "not_found", "Not found")

  @doc "The server could not read its data. The app keeps what it shows and tries again."
  def unavailable(conn) do
    conn
    |> put_resp_header("retry-after", "5")
    |> send_error(503, "temporarily_unavailable", "Try again shortly")
  end

  defp send_error(conn, status, error, message) do
    conn |> put_status(status) |> json(%{error: error, message: message})
  end
end
