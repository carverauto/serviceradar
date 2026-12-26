defmodule ServiceRadarWebNG.Test.HTTPWire do
  @moduledoc """
  A loopback listener for a plug, and the two clients a reverse proxy is to it:
  HTTP/1.1 over a plain socket and HTTP/2 with prior knowledge.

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
    socket
  end

  @doc """
  Sends one request on an HTTP/1.1 connection and returns
  `{status, headers, body}`, with lower-case header names.

  The body is sent from another process while the response is read, as a proxy
  does, so a server that answers before it has read the body is not blocked.
  """
  def http1(socket, method, path, headers, body) do
    head = [
      method,
      " ",
      path,
      " HTTP/1.1\r\nhost: localhost\r\ncontent-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]

    :ok = :gen_tcp.send(socket, head)
    sender = Task.async(fn -> :gen_tcp.send(socket, body) end)
    response = read_head(socket, "")
    Task.await(sender, @timeout)
    response
  end

  @doc "Returns `:closed` once the server closes the connection."
  def await_close(socket) do
    case :gen_tcp.recv(socket, 0, @timeout) do
      {:error, reason} when reason in [:closed, :econnreset] -> :closed
      other -> other
    end
  end

  @doc "Opens an HTTP/2 connection with prior knowledge."
  def open_http2(port) do
    {:ok, conn} = Mint.HTTP2.connect(:http, "127.0.0.1", port, mode: :passive)
    conn
  end

  @doc """
  Sends one request on an HTTP/2 connection and returns
  `{conn, {status, headers, body}}`.
  """
  def http2(conn, method, path, headers, body) do
    {:ok, conn, ref} = Mint.HTTP2.request(conn, method, path, headers, body)
    collect(conn, ref, %{headers: [], body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP2.recv(conn, 0, @timeout)

    acc =
      Enum.reduce(responses, acc, fn
        {:status, ^ref, status}, acc -> Map.put(acc, :status, status)
        {:headers, ^ref, headers}, acc -> %{acc | headers: acc.headers ++ headers}
        {:data, ^ref, data}, acc -> %{acc | body: acc.body <> data}
        {:done, ^ref}, acc -> Map.put(acc, :done, true)
        {:error, ^ref, reason}, _acc -> raise "HTTP/2 stream failed: #{inspect(reason)}"
        _other, acc -> acc
      end)

    if acc[:done], do: {conn, {acc.status, acc.headers, acc.body}}, else: collect(conn, ref, acc)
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

        {"content-length", length} = List.keyfind(headers, "content-length", 0)
        {status, headers, read_exact(socket, rest, String.to_integer(length))}

      [_incomplete] ->
        {:ok, data} = :gen_tcp.recv(socket, 0, @timeout)
        read_head(socket, buffer <> data)
    end
  end

  defp read_exact(_socket, buffer, length) when byte_size(buffer) >= length, do: buffer

  defp read_exact(socket, buffer, length) do
    {:ok, data} = :gen_tcp.recv(socket, 0, @timeout)
    read_exact(socket, buffer <> data, length)
  end
end
