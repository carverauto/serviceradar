defmodule ServiceRadarWebNGWeb.RefusedRequestBody do
  @moduledoc """
  Ends the connection after a response to a request whose body was not read to
  its end.

  An HTTP/1.x connection carries one request after another, so it can be reused
  only when the server knows that it has read the current body to its end. As a
  plug, this module registers a step that runs before any response to a request
  that carries a body. The step closes the connection unless the `conn` that
  sends the response came from a complete read through `read_body/2`, or was
  passed through `mark_read/1` by a reader that consumed the body another way.

  That covers a body refused part way, a response sent before the body was read,
  and a response sent from the `conn` that existed before the body was read.
  """

  @behaviour Plug

  @read_key :serviceradar_request_body_read

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if carries_body?(conn) do
      Plug.Conn.register_before_send(conn, &close_unless_read/1)
    else
      conn
    end
  end

  @doc """
  Reads the body like `Plug.Conn.read_body/2` and records a complete read on the
  returned `conn`.
  """
  @spec read_body(Plug.Conn.t(), Keyword.t()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(conn, opts \\ []) do
    case Plug.Conn.read_body(conn, opts) do
      {:ok, body, conn} -> {:ok, body, mark_read(conn)}
      other -> other
    end
  end

  @doc "Records that the body of this request was read to its end."
  @spec mark_read(Plug.Conn.t()) :: Plug.Conn.t()
  def mark_read(conn), do: Plug.Conn.put_private(conn, @read_key, true)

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

  defp close_unless_read(%{private: %{@read_key => true}} = conn), do: conn
  defp close_unless_read(conn), do: close_connection(conn)

  defp carries_body?(conn) do
    Plug.Conn.get_req_header(conn, "transfer-encoding") != [] or
      Enum.any?(Plug.Conn.get_req_header(conn, "content-length"), &positive_length?/1)
  end

  defp positive_length?(value) do
    case Integer.parse(String.trim(value)) do
      {0, ""} -> false
      _other -> true
    end
  end
end
