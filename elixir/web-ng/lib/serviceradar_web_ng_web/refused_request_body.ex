defmodule ServiceRadarWebNGWeb.RefusedRequestBody do
  @moduledoc """
  Prevents HTTP/1.x connection reuse when the responding `conn` cannot
  confirm that the server finished reading the request body.

  An HTTP/1.x connection carries one request after another, so it can be reused
  only when the server knows that it has read the current body to its end. As a
  plug, this module registers a step that runs before any response to a request
  that carries a body. The step closes the connection unless the `conn` that
  sends the response came from a complete read through `read_body/2` or
  `parse_to_end/3`.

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

  @doc """
  Runs `parse` on `conn` and records a complete read when the adapter reported
  the end of the body during it.

  For a parser that reads the body itself and may stop before its end, such as
  the multipart parser at a closing boundary. Whatever remains is read and
  discarded up to `limit` bytes; a body that does not end within them stays
  unrecorded. An HTTP/2 request has its own stream, so `parse` runs on it
  unchanged and nothing more is read.
  """
  @spec parse_to_end(Plug.Conn.t(), pos_integer(), (Plug.Conn.t() -> Plug.Conn.t())) :: Plug.Conn.t()
  def parse_to_end(%{adapter: adapter} = conn, limit, parse) do
    if http1?(conn), do: track_end(conn, adapter, limit, parse), else: parse.(conn)
  end

  defp track_end(conn, adapter, limit, parse) do
    parsed = parse.(%{conn | adapter: {__MODULE__, {adapter, false}}})
    {__MODULE__, {adapter, ended?}} = parsed.adapter
    parsed = %{parsed | adapter: adapter}

    if ended?, do: mark_read(parsed), else: discard_rest(parsed, limit)
  end

  @doc false
  def read_req_body({{module, state}, ended?}, opts) do
    case module.read_req_body(state, opts) do
      {:ok, data, state} -> {:ok, data, {{module, state}, true}}
      {:more, data, state} -> {:more, data, {{module, state}, ended?}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Adds `connection: close` to an HTTP/1.x response.

  HTTP/2 separates requests into streams and does not allow the header.
  """
  @spec close_connection(Plug.Conn.t()) :: Plug.Conn.t()
  def close_connection(conn) do
    if http1?(conn) do
      Plug.Conn.put_resp_header(conn, "connection", "close")
    else
      conn
    end
  end

  defp http1?(conn), do: Plug.Conn.get_http_protocol(conn) in [:"HTTP/1", :"HTTP/1.0", :"HTTP/1.1"]

  defp mark_read(conn), do: Plug.Conn.put_private(conn, @read_key, true)

  defp discard_rest(conn, limit) do
    case read_body(conn, length: limit, read_length: limit) do
      {status, _rest, conn} when status in [:ok, :more] -> conn
      {:error, _reason} -> conn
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
