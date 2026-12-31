defmodule ServiceRadar.NetworkConfig.RelayConsumer do
  @moduledoc """
  Reassembles bounded `record-relay:v1` chunks (`<= 256 KiB` per frame) from
  `serviceradar-ncm-chasm` on `addons.records.ncm.v1` (stream `ADDON_RECORDS`),
  verifies the reassembled SHA-256 digest, and forwards verbatim payloads to
  `ServiceRadar.NetworkConfig.Orchestrator.handle_relay_result/2`.
  """

  use GenServer

  alias ServiceRadar.Edge.AddonRecordsStream
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.NetworkConfig.Orchestrator

  require Logger

  @durable_name "serviceradar-ncm-records"
  @subject "addons.records.ncm.v1"
  @schema "serviceradar.ncm_record.v1"
  @ack_wait_ns 30_000_000_000
  @max_ack_pending 256

  def subject, do: @subject
  def durable_name, do: @durable_name
  def stream_name, do: AddonRecordsStream.stream_name()

  def durable_options do
    [
      stream_name: stream_name(),
      consumer_name: @durable_name,
      filter_subject: @subject,
      description: "NCM Chasm chunked record relay consumer for #{@subject}",
      ensure_stream: false,
      allow_stream_fallback: false,
      ack_policy: :explicit,
      ack_wait: @ack_wait_ns,
      max_deliver: -1,
      max_ack_pending: @max_ack_pending
    ]
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Ingest a single decoded relay chunk into the in-memory reassembly buffer.
  Returns `{:pending, map}` until all chunks arrive, `{:ok, result_map}` once
  reassembled and SHA-256 verified, or `{:error, reason}`.
  """
  @spec ingest_chunk(map(), map()) ::
          {:pending, map()} | {:ok, map(), map()} | {:error, term(), map()}
  def ingest_chunk(buffer, %{"schema" => @schema} = chunk) when is_map(buffer) do
    key = chunk_key(chunk)
    index = Map.get(chunk, "chunk_index")
    total = Map.get(chunk, "total_chunks")

    if not is_integer(index) or not is_integer(total) or total < 1 or index < 0 or index >= total do
      {:error, :invalid_chunk_index, buffer}
    else
      case Base.decode64(Map.get(chunk, "data_b64", "")) do
        {:ok, raw_bytes} ->
          entry =
            Map.get(buffer, key, %{
              meta: chunk,
              total: total,
              chunks: %{}
            })

          updated_chunks = Map.put(entry.chunks, index, raw_bytes)
          meta = if index == 0, do: chunk, else: entry.meta

          if map_size(updated_chunks) == total do
            reassembled =
              0..(total - 1)
              |> Enum.map(&Map.fetch!(updated_chunks, &1))
              |> IO.iodata_to_binary()

            actual_hash = :sha256 |> :crypto.hash(reassembled) |> Base.encode16(case: :lower)
            expected_hash = String.downcase(Map.get(meta, "total_sha256", ""))

            next_buffer = Map.delete(buffer, key)

            if expected_hash != "" and actual_hash != expected_hash do
              {:error, :sha256_mismatch, next_buffer}
            else
              result = %{
                "return_id" => Map.get(meta, "return_id"),
                "operation" => Map.get(meta, "operation"),
                "device_uid" => Map.get(meta, "device_uid"),
                "config_kind" => Map.get(meta, "config_kind"),
                "vendor_syntax" => Map.get(meta, "vendor_syntax"),
                "status" => Map.get(meta, "status"),
                "error" => Map.get(meta, "error"),
                "host_key_sha256" => Map.get(meta, "host_key_sha256"),
                "trace_redacted" => Map.get(meta, "trace_redacted", ""),
                "body" => reassembled
              }

              {:ok, result, next_buffer}
            end
          else
            updated_entry = %{entry | meta: meta, chunks: updated_chunks}
            {:pending, Map.put(buffer, key, updated_entry)}
          end

        :error ->
          {:error, :invalid_base64, buffer}
      end
    end
  end

  def ingest_chunk(buffer, _chunk), do: {:error, :unsupported_schema, buffer}

  @impl true
  def init(opts) do
    handler = Keyword.get(opts, :handler, &Orchestrator.handle_relay_result/1)
    {:ok, %{chunks: %{}, handler: handler, conn: nil, inbox: nil}, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    _ = Task.start(fn -> ServiceRadar.NetworkConfig.Search.ensure_bm25_indexes() end)
    inbox = "_INBOX.ncm_records." <> Ecto.UUID.generate()

    with {:ok, conn} <- Connection.get(),
         {:ok, _} <- JetstreamConsumer.ensure_durable(conn, durable_options()),
         {:ok, _} <- Gnat.sub(conn, self(), inbox) do
      Process.monitor(conn)
      send(self(), :poll)
      {:noreply, %{state | conn: conn, inbox: inbox}}
    else
      _ ->
        Process.send_after(self(), :reconnect, 5_000)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:reconnect, state), do: {:noreply, state, {:continue, :connect}}

  def handle_info(:poll, %{conn: conn, inbox: inbox} = state) when not is_nil(conn) do
    payload = Jason.encode!(%{batch: 16, no_wait: true})

    _ =
      Gnat.pub(conn, "$JS.API.CONSUMER.MSG.NEXT.#{stream_name()}.#{@durable_name}", payload,
        reply_to: inbox
      )

    Process.send_after(self(), :poll, 1_000)
    {:noreply, state}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info({:msg, %{body: body, reply_to: reply_to}}, state) do
    next_state =
      case Jason.decode(body) do
        {:ok, decoded} ->
          case ingest_chunk(state.chunks, decoded) do
            {:pending, buf} ->
              ack(state.conn, reply_to)
              %{state | chunks: buf}

            {:ok, result, buf} ->
              _ = state.handler.(result)
              ack(state.conn, reply_to)
              %{state | chunks: buf}

            {:error, reason, buf} ->
              Logger.warning("NCM relay chunk rejected: #{inspect(reason)}")
              ack(state.conn, reply_to)
              %{state | chunks: buf}
          end

        _ ->
          ack(state.conn, reply_to)
          state
      end

    {:noreply, next_state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    Process.send_after(self(), :reconnect, 5_000)
    {:noreply, %{state | conn: nil, inbox: nil}}
  end

  defp chunk_key(chunk) do
    {
      Map.get(chunk, "return_id") || "",
      Map.get(chunk, "device_uid") || "",
      Map.get(chunk, "total_sha256") || ""
    }
  end

  defp ack(nil, _reply_to), do: :ok
  defp ack(_conn, nil), do: :ok
  defp ack(conn, reply_to), do: Gnat.pub(conn, reply_to, "+ACK")
end
