defmodule ServiceRadar.WebRTC.RelayMonitor.ClientTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.TestSupport.RelayStatusFixtures
  alias ServiceRadar.WebRTC.RelayMonitor.Client

  @moduletag :db_free

  # Bounds a failing test only; no assertion waits for it to pass.
  @fail_after_ms 20_000

  # Answers one request with `answer` and then holds the connection open.
  defp relay_answering(answer) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, packet: :raw])

    {:ok, port} = :inet.port(listener)

    serve = fn ->
      {:ok, socket} = :gen_tcp.accept(listener)
      {:ok, "GET /status HTTP/1.1\r\n" <> _headers} = :gen_tcp.recv(socket, 0)
      _ = :gen_tcp.send(socket, answer)
      {:error, _closed} = :gen_tcp.recv(socket, 0)
    end

    start_supervised!(Supervisor.child_spec({Task, serve}, id: port))

    port
  end

  defp http(status, body),
    do: ["HTTP/1.1 #{status}\r\ncontent-length: #{IO.iodata_length(body)}\r\n\r\n", body]

  defp fetch(port), do: Client.fetch("127.0.0.1", port, timeout_ms: @fail_after_ms)

  test "reads a status document" do
    port = relay_answering(http("200 OK", Jason.encode!(RelayStatusFixtures.document())))

    assert {:ok, document} = fetch(port)
    assert document.instance == "relay-a"
    assert document.started_at == ~U[2026-12-01 08:00:00.123456Z]
    assert document.gauges[{"allocations", %{}}] == 6

    assert document.gauges[{"receive_buffer_granted", %{"socket_class" => "client_udp"}}] ==
             4_194_304

    # The relay reports 0 for a size it does not know.
    refute Map.has_key?(
             document.gauges,
             {"send_buffer_granted", %{"socket_class" => "client_udp"}}
           )

    assert document.counters[{"cpu_throttled", %{}}] == 0
  end

  test "a relay without cgroup v2 has no CPU figures" do
    body = Jason.encode!(RelayStatusFixtures.document(%{["cpu"] => nil}))

    assert {:ok, document} = fetch(relay_answering(http("200 OK", body)))
    refute Map.has_key?(document.counters, {"cpu_throttled", %{}})
  end

  test "an answer that is not a complete document is refused" do
    unreadable = [
      "not json",
      "[]",
      Jason.encode!(RelayStatusFixtures.document(%{["client_udp"] => %{}})),
      Jason.encode!(RelayStatusFixtures.document(%{["relay_ports", "in_use"] => "6"})),
      Jason.encode!(RelayStatusFixtures.document(%{["relay_udp", "receive_drops"] => -1})),
      Jason.encode!(RelayStatusFixtures.document(%{["relay_ports", "capacity"] => 0})),
      Jason.encode!(RelayStatusFixtures.document(%{["ready"] => nil})),
      Jason.encode!(RelayStatusFixtures.document(%{["instance"] => ""}))
    ]

    for body <- unreadable do
      port = relay_answering(http("200 OK", body))
      assert {body, fetch(port)} == {body, {:error, "unreadable document"}}
    end
  end

  test "an answer with another status is refused" do
    port = relay_answering(http("503 Service Unavailable", ""))
    assert fetch(port) == {:error, "HTTP status 503"}
  end

  test "an answer without end is refused at the size limit" do
    port =
      relay_answering([
        "HTTP/1.1 200 OK\r\ncontent-length: 1000000000\r\n\r\n",
        :binary.copy(" ", 128 * 1024)
      ])

    assert fetch(port) == {:error, "document too large"}
  end

  test "a relay that starts an answer and stops is given up at the deadline" do
    port = relay_answering("HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\n{")
    assert Client.fetch("127.0.0.1", port, timeout_ms: 50) == {:error, "timeout"}
  end

  test "a closed port is a failed connection" do
    {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    assert fetch(port) == {:error, "connection failed"}
  end
end
