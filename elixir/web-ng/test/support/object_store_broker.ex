defmodule ServiceRadarWebNG.Test.ObjectStoreBroker do
  @moduledoc """
  A loopback NATS server whose object stores accept every write, for a route
  that answers only after it has stored an object.

  It speaks the part of the NATS client protocol that such a write uses: every
  bucket exists and is empty, every message to a bucket is acknowledged, and
  nothing is kept, so an object cannot be read back.

  The client takes the name of the application's NATS connection, so only
  `async: false` tests may use it.
  """

  alias ServiceRadar.NATS.Connection
  alias ServiceRadarWebNG.FieldSurveyArtifactStore

  @timeout 10_000

  @doc "Starts the server and the application's connection to it for the rest of the test."
  def start! do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, packet: :line, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    ExUnit.Callbacks.start_supervised!({Task, fn -> serve(listener) end})

    ExUnit.Callbacks.start_supervised!(%{
      id: Gnat,
      start: {Gnat, :start_link, [%{host: "127.0.0.1", port: port}, [name: Connection.connection_name()]]},
      restart: :temporary
    })

    :ok
  end

  defp serve(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)
    :ok = :gen_tcp.send(socket, ["INFO ", Jason.encode!(%{headers: true, max_payload: 1_048_576}), "\r\n"])
    serve_commands(socket, nil)
  end

  # `inbox` is the subscription id under which the client receives its replies.
  defp serve_commands(socket, inbox) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, line} -> serve_commands(socket, command(String.split(line), socket, inbox))
      {:error, _closed} -> :ok
    end
  end

  defp command(["SUB", "_INBOX." <> _rest, id], _socket, _inbox), do: id

  defp command(["PING"], socket, inbox) do
    :ok = :gen_tcp.send(socket, "PONG\r\n")
    inbox
  end

  defp command([publish, subject | fields], socket, inbox) when publish in ["PUB", "HPUB"] do
    skip_payload(socket, fields |> List.last() |> String.to_integer())

    with ["_INBOX." <> _rest = reply_to | _sizes] <- fields do
      body = Jason.encode!(reply(subject))
      size = Integer.to_string(byte_size(body))
      :ok = :gen_tcp.send(socket, ["MSG ", reply_to, " ", inbox, " ", size, "\r\n", body, "\r\n"])
    end

    inbox
  end

  defp command(_other, _socket, inbox), do: inbox

  defp skip_payload(socket, size) do
    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, _payload} = :gen_tcp.recv(socket, size + byte_size("\r\n"), @timeout)
    :ok = :inet.setopts(socket, packet: :line)
  end

  # The bucket already has the default cap, so the store has nothing to resize.
  defp reply("$JS.API.STREAM.INFO." <> stream) do
    %{
      created: "2026-01-01T00:00:00Z",
      config: %{name: stream, max_bytes: FieldSurveyArtifactStore.default_max_bucket_bytes(), max_msg_size: -1},
      state: %{
        bytes: 0,
        messages: 0,
        consumer_count: 0,
        first_seq: 0,
        first_ts: nil,
        last_seq: 0,
        last_ts: nil
      }
    }
  end

  defp reply("$O." <> subject) do
    [bucket | _rest] = String.split(subject, ".")
    %{stream: "OBJ_" <> bucket, seq: 1}
  end

  defp reply(_subject), do: %{error: %{code: 404, description: "not found"}}
end
