defmodule ServiceRadar.Test.CameraRecording.NVRPeers do
  @moduledoc false

  import ExUnit.Callbacks

  # The NVR client's 4-byte zero end marker as a chunk, then the chunked body end.
  @ingest_request_end "4\r\n" <> <<0::32>> <> "\r\n0\r\n\r\n"

  def write_nvr_mtls_certs(dir) do
    File.mkdir_p!(dir)
    algorithm = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    certs =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: algorithm,
          intermediates: [],
          peer: algorithm ++ [extensions: [san]]
        },
        client_chain: %{root: algorithm, intermediates: [], peer: algorithm}
      })

    for {prefix, tls} <- [{"server", certs.server_config}, {"client", certs.client_config}] do
      {key_type, key_der} = tls[:key]

      File.write!(
        Path.join(dir, "#{prefix}.pem"),
        :public_key.pem_encode([{:Certificate, tls[:cert], :not_encrypted}])
      )

      File.write!(
        Path.join(dir, "#{prefix}-key.pem"),
        :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
      )

      File.write!(
        Path.join(dir, "#{prefix}-ca.pem"),
        :public_key.pem_encode(Enum.map(tls[:cacerts], &{:Certificate, &1, :not_encrypted}))
      )
    end

    client_der = certs.client_config[:cert]

    %{
      server_cert: Path.join(dir, "server.pem"),
      server_key: Path.join(dir, "server-key.pem"),
      server_ca: Path.join(dir, "server-ca.pem"),
      client_cert: Path.join(dir, "client.pem"),
      client_key: Path.join(dir, "client-key.pem"),
      client_ca: Path.join(dir, "client-ca.pem"),
      client_sha256: Base.encode16(:crypto.hash(:sha256, client_der), case: :lower)
    }
  end

  def start_dropping_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)

    pid =
      spawn(fn ->
        dropping_peer_loop(listen, notify_pid, 0)
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp dropping_peer_loop(listen, notify_pid, count) do
    case :ssl.transport_accept(listen, 10_000) do
      {:ok, transport} ->
        next_count = count + 1

        case :ssl.handshake(transport, 5_000) do
          {:ok, ssl_sock} ->
            _ = read_until_body_started(ssl_sock, <<>>)
            _ = :ssl.close(ssl_sock)
            send(notify_pid, {:nvr0_closed_mid_stream, next_count})

          _ ->
            :ok
        end

        dropping_peer_loop(listen, notify_pid, next_count)

      _ ->
        :ok
    end
  end

  defp read_until_body_started(ssl_sock, acc) do
    if String.contains?(acc, "\r\n\r\n") and byte_size(acc) > 350 do
      acc
    else
      case :ssl.recv(ssl_sock, 0, 5_000) do
        {:ok, chunk} -> read_until_body_started(ssl_sock, acc <> chunk)
        _ -> acc
      end
    end
  end

  # Answers as the NVR does when it refuses a stream mid-body, then keeps reading
  # until the client closes, as for each connection it accepts.
  def start_refusing_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> refusing_peer_loop(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp refusing_peer_loop(listen, notify_pid) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000) do
      _ = read_until_body_started(ssl_sock, <<>>)
      body = ~s({"error":"ingest_incomplete"})
      status = "HTTP/1.1 422 Unprocessable Entity\r\n"
      headers = "content-type: application/json\r\nconnection: close\r\n"
      length = "content-length: #{byte_size(body)}\r\n\r\n"
      :ok = :ssl.send(ssl_sock, [status, headers, length, body])
      send(notify_pid, :nvr_refused_mid_stream)
      holding_peer_read(ssl_sock)
      _ = :ssl.close(ssl_sock)
      refusing_peer_loop(listen, notify_pid)
    end
  end

  # Reads each connection it accepts until the client closes and never answers,
  # so only the client can end a request.
  def start_reading_tls_peer(certs) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> reading_peer_loop(listen) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    {port, pid}
  end

  defp reading_peer_loop(listen) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000) do
      holding_peer_read(ssl_sock)
      _ = :ssl.close(ssl_sock)
      reading_peer_loop(listen)
    end
  end

  def start_holding_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> holding_peer_accept(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp holding_peer_accept(listen, notify_pid) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000) do
      send(notify_pid, :nvr_holding_peer_accepted)
      holding_peer_read(ssl_sock)
    end
  end

  defp holding_peer_read(ssl_sock) do
    case :ssl.recv(ssl_sock, 0, 30_000) do
      {:ok, _chunk} -> holding_peer_read(ssl_sock)
      _ -> :ok
    end
  end

  def start_forbidding_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)

    pid =
      spawn(fn ->
        case :ssl.transport_accept(listen, 10_000) do
          {:ok, sock} ->
            _ = :ssl.close(sock)
            send(notify_pid, {:unexpected_nvr1_failover, port})

          _ ->
            :ok
        end
      end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    port
  end

  defp tls_server_opts(certs) do
    [
      :binary,
      ip: {127, 0, 0, 1},
      active: false,
      reuseaddr: true,
      verify: :verify_peer,
      fail_if_no_peer_cert: true,
      cacertfile: String.to_charlist(certs.server_ca),
      certfile: String.to_charlist(certs.server_cert),
      keyfile: String.to_charlist(certs.server_key)
    ]
  end

  def free_local_port do
    {:ok, sock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(sock)
    :ok = :gen_tcp.close(sock)
    port
  end

  # Reads the ingest request through its end marker and body end, reports that,
  # then answers with the seal response it is handed and waits for the close.
  def start_sealing_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> sealing_peer_accept(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    {port, pid}
  end

  defp sealing_peer_accept(listen, notify_pid) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         {:ok, ssl_sock} <- :ssl.handshake(transport, 5_000),
         :ok <- read_until_request_end(ssl_sock, <<>>) do
      send(notify_pid, :nvr_sealing_peer_request_complete)

      receive do
        {:seal, body} ->
          headers = "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n"
          :ok = :ssl.send(ssl_sock, ["HTTP/1.1 200 OK\r\n", headers, body])
          _ = :ssl.recv(ssl_sock, 0, 15_000)
      end
    end
  end

  defp read_until_request_end(ssl_sock, tail) do
    with {:ok, chunk} <- :ssl.recv(ssl_sock, 0, 10_000) do
      seen = tail <> chunk
      keep = min(byte_size(seen), byte_size(@ingest_request_end))
      tail = binary_part(seen, byte_size(seen) - keep, keep)
      if tail == @ingest_request_end, do: :ok, else: read_until_request_end(ssl_sock, tail)
    end
  end

  # Answers the ingest request with the receipt it is handed, then answers the
  # descriptor read on the next connection with the status and body it is handed,
  # reporting that read's request line.
  def start_registering_tls_peer(certs, notify_pid) do
    {:ok, listen} = :ssl.listen(0, tls_server_opts(certs))
    {:ok, {_addr, port}} = :ssl.sockname(listen)
    pid = spawn(fn -> registering_peer_accept(listen, notify_pid) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      _ = :ssl.close(listen)
    end)

    {port, pid}
  end

  defp registering_peer_accept(listen, notify_pid) do
    with {:ok, ingest} <- accept_tls_peer(listen),
         :ok <- read_until_request_end(ingest, <<>>) do
      send(notify_pid, :nvr_sealing_peer_request_complete)

      receive do
        {:seal, body} -> answer_tls_peer(ingest, 200, body)
      end

      _ = :ssl.close(ingest)

      with {:ok, read} <- accept_tls_peer(listen),
           {:ok, request_line} <- read_request_line(read, <<>>) do
        send(notify_pid, {:nvr_descriptor_read, request_line})

        receive do
          {:descriptor, status, body} -> answer_tls_peer(read, status, body)
        end

        _ = :ssl.recv(read, 0, 5_000)
      end
    end
  end

  defp accept_tls_peer(listen) do
    with {:ok, transport} <- :ssl.transport_accept(listen, 10_000),
         do: :ssl.handshake(transport, 5_000)
  end

  defp read_request_line(ssl_sock, seen) do
    case :binary.split(seen, "\r\n\r\n") do
      [head, _rest] ->
        {:ok, head |> String.split("\r\n") |> hd()}

      [_partial] ->
        with {:ok, chunk} <- :ssl.recv(ssl_sock, 0, 10_000),
             do: read_request_line(ssl_sock, seen <> chunk)
    end
  end

  defp answer_tls_peer(ssl_sock, status, body) do
    headers =
      "content-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n"

    :ok = :ssl.send(ssl_sock, ["HTTP/1.1 #{status} Answer\r\n", headers, body])
  end
end
