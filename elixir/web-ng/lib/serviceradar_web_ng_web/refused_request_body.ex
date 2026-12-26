defmodule ServiceRadarWebNGWeb.RefusedRequestBody do
  @moduledoc """
  Ends the connection after the response to a refused request body.

  An HTTP/1.x connection carries one request after another, so it can be reused
  only when the server knows that it has read the current body to its end. That
  is not known when the body is refused part way, or when the response is sent
  from the `conn` that existed before the body was read. Pipe that `conn`
  through `close_connection/1` before sending.

  A response sent from the `conn` that a complete read returned does not need it.
  """

  @doc """
  Adds `connection: close` to an HTTP/1.x response.

  HTTP/2 separates requests into streams and does not allow the header.
  """
  @spec close_connection(Plug.Conn.t()) :: Plug.Conn.t()
  def close_connection(conn) do
    if Plug.Conn.get_http_protocol(conn) in [:"HTTP/1", :"HTTP/1.0", :"HTTP/1.1"] do
      Plug.Conn.put_resp_header(conn, "connection", "close")
    else
      conn
    end
  end
end
