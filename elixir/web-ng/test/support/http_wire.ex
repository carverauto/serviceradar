defmodule ServiceRadarWebNG.Test.HTTPWire do
  @moduledoc """
  A loopback listener for a plug, and the two clients a reverse proxy is to it:
  HTTP/1.1 and HTTP/2, over plain sockets or TLS.

  Every call waits on the socket and gives up after ten seconds, so a server
  that keeps a connection open where it should close it fails the test instead
  of hanging it.
  """

  @timeout 10_000

  @doc "Serves `plug` on an ephemeral loopback port for the rest of the test."
  def listen!(plug) do
    spec = {Bandit, plug: plug, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
    pid = ExUnit.Callbacks.start_supervised!(Supervisor.child_spec(spec, id: make_ref()))
    {:ok, {_address, port}} = ThousandIsland.listener_info(pid)
    port
  end

  @doc "Opens an HTTP/1.1 connection."
  def open_http1(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw], @timeout)
    {:gen_tcp, socket}
  end

  @doc "Opens an HTTP/1.1 connection over TLS with the client options `tls`."
  def open_https1(port, tls) do
    options = [:binary, active: false, packet: :raw, alpn_advertised_protocols: ["http/1.1"]] ++ tls
    {:ok, socket} = :ssl.connect(~c"localhost", port, options, @timeout)
    {:ssl, socket}
  end

  @doc """
  Sends one request on an HTTP/1.1 connection and returns
  `{status, headers, body}`, with lower-case header names.

  The body is sent from another process while the response is read, as a proxy
  does, so a server that answers before it has read the body is not blocked.
  """
  def http1(connection, method, path, headers, body) do
    exchange(connection, method, path, [{"content-length", Integer.to_string(byte_size(body))} | headers], body)
  end

  @doc """
  Like `http1/5`, with `transfer-encoding: chunked` in place of a content length.

  Each binary in `chunks` becomes one chunk. None may be empty, because an empty
  chunk ends the body.
  """
  def http1_chunked(connection, method, path, headers, chunks) do
    framed = Enum.map(chunks, fn chunk -> [Integer.to_string(byte_size(chunk), 16), "\r\n", chunk, "\r\n"] end)
    exchange(connection, method, path, [{"transfer-encoding", "chunked"} | headers], [framed, "0\r\n\r\n"])
  end

  @doc "Returns `:closed` once the server closes the connection."
  def await_close({transport, socket}) do
    case transport.recv(socket, 0, @timeout) do
      {:error, reason} when reason in [:closed, :econnreset] -> :closed
      other -> other
    end
  end

  @doc "Opens an HTTP/2 connection with prior knowledge."
  def open_http2(port) do
    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", port, mode: :passive)
    conn
  end

  @doc "Opens an HTTP/2 connection over TLS with the client options `tls`."
  def open_https2(port, tls) do
    {:ok, conn} = Mint.HTTP2.connect(:https, "localhost", port, mode: :passive, transport_opts: tls)
    conn
  end

  @doc """
  Sends one request on an HTTP/2 connection and returns
  `{conn, {status, headers, body}}`.

  The body goes out as flow control allows, and stops once the response is
  complete, so a server that answers before it has read the body is not
  blocked. With `end_stream?` false the stream stays open after the body.
  """
  def http2(conn, method, path, headers, body, end_stream? \\ true) do
    {:ok, conn, ref} = Mint.HTTP2.request(conn, method, path, headers, :stream)
    stream(conn, ref, body, %{headers: [], body: "", end_stream?: end_stream?})
  end

  defp exchange({transport, socket} = connection, method, path, headers, body) do
    head = [
      method,
      " ",
      path,
      " HTTP/1.1\r\nhost: localhost\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]

    :ok = transport.send(socket, head)
    sender = Task.async(fn -> transport.send(socket, body) end)
    response = read_head(connection, "")
    Task.await(sender, @timeout)
    response
  end

  defp stream(conn, _ref, _body, %{done: true} = acc), do: result(conn, acc)

  defp stream(conn, ref, "", %{end_stream?: false} = acc), do: collect(conn, ref, acc)

  defp stream(conn, ref, "", acc) do
    case Mint.HTTP2.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> collect(conn, ref, acc)
      {:error, conn, _reason} -> collect(conn, ref, acc)
    end
  end

  defp stream(conn, ref, body, acc) do
    window = min(Mint.HTTP2.get_window_size(conn, :connection), Mint.HTTP2.get_window_size(conn, {:request, ref}))
    size = Enum.min([window, 16_384, byte_size(body)])

    if size == 0 do
      {conn, acc} = receive_frames(conn, ref, acc)
      stream(conn, ref, body, acc)
    else
      <<chunk::binary-size(^size), rest::binary>> = body

      case Mint.HTTP2.stream_request_body(conn, ref, chunk) do
        {:ok, conn} -> stream(conn, ref, rest, acc)
        {:error, conn, _reason} -> collect(conn, ref, acc)
      end
    end
  end

  defp result(conn, acc), do: {conn, {acc.status, acc.headers, acc.body}}

  defp collect(conn, _ref, %{done: true} = acc), do: result(conn, acc)

  defp collect(conn, ref, acc) do
    {conn, acc} = receive_frames(conn, ref, acc)
    collect(conn, ref, acc)
  end

  defp receive_frames(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP2.recv(conn, 0, @timeout)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, acc -> Map.put(acc, :status, status)
        {:headers, ^ref, headers}, acc -> %{acc | headers: acc.headers ++ headers}
        {:data, ^ref, data}, acc -> %{acc | body: acc.body <> data}
        {:done, ^ref}, acc -> Map.put(acc, :done, true)
        {:error, ^ref, _reason}, %{done: true} = acc -> acc
        {:error, ^ref, reason}, _acc -> raise "HTTP/2 stream failed: #{inspect(reason)}"
        _other, acc -> acc
      end)

    {conn, acc}
  end

  defp read_head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        ["HTTP/1.1 " <> status_line | lines] = String.split(head, "\r\n")
        {status, _reason} = Integer.parse(status_line)

        headers =
          Enum.map(lines, fn line ->
            [name, value] = String.split(line, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end)

        cond do
          status in 100..199 ->
            read_head(socket, rest)

          status in [204, 304] ->
            {status, headers, ""}

          true ->
            {"content-length", length} = List.keyfind(headers, "content-length", 0)
            {status, headers, read_exact(socket, rest, String.to_integer(length))}
        end

      [_incomplete] ->
        read_head(socket, buffer <> recv!(socket))
    end
  end

  defp read_exact(_socket, buffer, length) when byte_size(buffer) >= length, do: buffer

  defp read_exact(socket, buffer, length), do: read_exact(socket, buffer <> recv!(socket), length)

  defp recv!({transport, socket}) do
    {:ok, data} = transport.recv(socket, 0, @timeout)
    data
  end
end
