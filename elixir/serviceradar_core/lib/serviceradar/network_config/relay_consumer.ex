defmodule ServiceRadar.NetworkConfig.RelayConsumer do
  @moduledoc """
  Reassembles bounded `record-relay:v1` chunks (`<= 256 KiB` per frame) from
  `serviceradar-ncm-chasm` on `addons.records.ncm.v1` (stream `ADDON_RECORDS`),
  verifies the attested `Sr-Agent-Id` / `Sr-Addon-Instance` origin against an
  enabled, approved `ncm` `AddonAssignment`, validates chunk consistency, byte
  length, and SHA-256 digest, and forwards verified payloads to
  `ServiceRadar.NetworkConfig.Orchestrator.handle_relay_result/2`.

  Incomplete chunks are NOT acknowledged until the entire payload is reassembled
  and durably committed by the handler; handler failures send `-NAK` across all
  buffered chunk handles so JetStream redelivers cleanly without data loss.
  """

  use GenServer

  alias ServiceRadar.Edge.AddonRecordsStream
  alias ServiceRadar.NATS.Connection
  alias ServiceRadar.NATS.JetstreamConsumer
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.TargetResolver

  require Logger

  @durable_name "serviceradar-ncm-records"
  @subject "addons.records.ncm.v1"
  @schema "serviceradar.ncm_record.v1"
  @ack_wait_ns 60_000_000_000
  @max_ack_pending 16_384
  @max_buffered_frames 12_288
  @max_total_chunks 2048
  @max_total_bytes 64 * 1024 * 1024
  @progress_interval_ms 20_000
  @sha256_regex ~r/\A[0-9a-f]{64}\z/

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
  Ingest a single decoded relay chunk (with optional attested `{agent_id, instance}`
  origin metadata) into the reassembly buffer.

  Returns:
  - `{:pending, buffer}` while waiting for remaining chunks
  - `{:ok, verified_result, buffer, ack_handles}` once all chunks arrive and pass
    consistency, byte-length, and SHA-256 verification
  - `{:error, reason, buffer, ack_handles}` on invalid or inconsistent frames
  """
  @spec ingest_chunk(map(), map(), keyword()) ::
          {:pending, map()}
          | {:ok, map(), map(), [term()]}
          | {:error, term(), map(), [term()]}
  def ingest_chunk(buffer, chunk, opts \\ [])

  def ingest_chunk(buffer, %{"schema" => @schema} = chunk, opts) when is_map(buffer) do
    origin = Keyword.get(opts, :origin)
    ack_handle = Keyword.get(opts, :ack_handle)

    with :ok <- validate_chunk_frame(chunk),
         {:ok, raw_bytes} <- decode_chunk_bytes(chunk) do
      key = chunk_key(chunk, origin)
      index = chunk["chunk_index"]
      total = chunk["total_chunks"]
      total_bytes = chunk["total_bytes"]
      total_sha = String.downcase(chunk["total_sha256"])

      existing = Map.get(buffer, key)

      case merge_entry(
             existing,
             chunk,
             origin,
             total,
             total_bytes,
             total_sha,
             index,
             raw_bytes,
             ack_handle
           ) do
        {:error, reason, dropped_handles} ->
          {:error, reason, Map.delete(buffer, key), dropped_handles}

        {:ok, entry} ->
          if map_size(entry.chunks) == total do
            finalize_reassembly(buffer, key, entry)
          else
            {:pending, Map.put(buffer, key, entry)}
          end
      end
    else
      {:error, reason} ->
        handles = if is_nil(ack_handle), do: [], else: [ack_handle]
        {:error, reason, buffer, handles}
    end
  end

  def ingest_chunk(buffer, _chunk, opts) do
    ack_handle = Keyword.get(opts, :ack_handle)
    handles = if is_nil(ack_handle), do: [], else: [ack_handle]
    {:error, :unsupported_schema, buffer, handles}
  end

  @doc "Extract and verify attested `sr-agent-id` and `sr-addon-instance` headers."
  @spec verify_origin(list() | map() | nil, keyword()) ::
          {:ok, %{agent_id: String.t(), addon_instance: String.t()}} | {:error, term()}
  def verify_origin(headers, opts \\ []) do
    verifier =
      Keyword.get(opts, :assignment_verifier, &TargetResolver.verify_attested_assignment/2)

    with agent_id when is_binary(agent_id) and agent_id != "" <- header(headers, "sr-agent-id"),
         instance when is_binary(instance) and instance != "" <-
           header(headers, "sr-addon-instance"),
         :ok <- verifier.(agent_id, instance) do
      {:ok, %{agent_id: agent_id, addon_instance: instance}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :missing_attested_origin}
    end
  end

  @impl true
  def init(opts) do
    handler = Keyword.get(opts, :handler, &Orchestrator.handle_relay_result/1)

    assignment_verifier =
      Keyword.get(opts, :assignment_verifier, &TargetResolver.verify_attested_assignment/2)

    state = %{
      chunks: %{},
      handler: handler,
      assignment_verifier: assignment_verifier,
      conn: nil,
      inbox: nil
    }

    if Keyword.get(opts, :connect_on_boot, true) do
      {:ok, state, {:continue, :connect}}
    else
      {:ok, state}
    end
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
      Process.send_after(self(), :progress, @progress_interval_ms)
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
    buffered = buffered_frame_count(state.chunks)
    room = max(@max_buffered_frames - buffered, 0)

    if room > 0 do
      payload = Jason.encode!(%{batch: min(room, 64), no_wait: true})

      _ =
        Gnat.pub(conn, "$JS.API.CONSUMER.MSG.NEXT.#{stream_name()}.#{@durable_name}", payload,
          reply_to: inbox
        )
    end

    Process.send_after(self(), :poll, 1_000)
    {:noreply, state}
  end

  def handle_info(:poll, state), do: {:noreply, state}

  def handle_info(:progress, %{conn: conn} = state) when not is_nil(conn) do
    state.chunks
    |> Map.values()
    |> Enum.flat_map(fn entry -> Map.values(entry.handles) end)
    |> then(&ack_all(conn, &1, "+WPI"))

    Process.send_after(self(), :progress, @progress_interval_ms)
    {:noreply, state}
  end

  def handle_info(:progress, state), do: {:noreply, state}

  def handle_info({:msg, %{body: body, reply_to: reply_to} = msg}, state) do
    headers = Map.get(msg, :headers) || []

    next_state =
      with {:ok, origin} <- verify_origin(headers, assignment_verifier: state.assignment_verifier),
           {:ok, decoded} when is_map(decoded) <- Jason.decode(body) do
        {chunks, evicted_handles} = maybe_evict_for_budget(state.chunks, decoded, origin)
        if evicted_handles != [], do: ack_all(state.conn, evicted_handles, "-NAK")

        case ingest_chunk(chunks, decoded, origin: origin, ack_handle: reply_to) do
          {:pending, buf} ->
            {buf, released} = drain_released_handles(buf)
            if released != [], do: ack_all(state.conn, released, "+ACK")
            %{state | chunks: buf}

          {:ok, result, buf, handles} ->
            case safe_handle(state.handler, result) do
              :ok ->
                ack_all(state.conn, handles, "+ACK")

              {:error, :rejected} ->
                Logger.warning("NCM relay result permanently rejected")
                ack_all(state.conn, handles, "+ACK")

              {:error, reason} ->
                Logger.warning("NCM relay handler failed; nacking chunks for redelivery",
                  reason: inspect(reason)
                )

                ack_all(state.conn, handles, "-NAK")
            end

            %{state | chunks: buf}

          {:error, reason, buf, handles} ->
            Logger.warning("NCM relay chunk rejected: #{inspect(reason)}")
            ack_all(state.conn, handles, "+ACK")
            %{state | chunks: buf}
        end
      else
        {:error, %Ash.Error.Unknown{} = reason} ->
          Logger.warning("NCM relay origin check transiently unavailable",
            reason: inspect(reason)
          )

          ack_all(state.conn, [reply_to], "-NAK")
          state

        {:error, reason} ->
          Logger.warning("NCM relay message rejected: #{inspect(reason)}")
          ack_all(state.conn, [reply_to], "+ACK")
          state

        _ ->
          ack_all(state.conn, [reply_to], "+ACK")
          state
      end

    {:noreply, next_state}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    Process.send_after(self(), :reconnect, 5_000)
    {:noreply, %{state | conn: nil, inbox: nil}}
  end

  defp safe_handle(handler, result) do
    handler.(result)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp validate_chunk_frame(chunk) do
    index = Map.get(chunk, "chunk_index")
    total = Map.get(chunk, "total_chunks")
    total_bytes = Map.get(chunk, "total_bytes")
    total_sha = Map.get(chunk, "total_sha256")
    device_uid = Map.get(chunk, "device_uid")
    operation = Map.get(chunk, "operation")
    config_kind = Map.get(chunk, "config_kind")
    vendor_syntax = Map.get(chunk, "vendor_syntax")
    status = Map.get(chunk, "status")
    return_id = Map.get(chunk, "return_id")

    cond do
      not is_integer(total) or total < 1 or total > @max_total_chunks ->
        {:error, :invalid_total_chunks}

      not is_integer(index) or index < 0 or index >= total ->
        {:error, :invalid_chunk_index}

      not is_integer(total_bytes) or total_bytes < 0 or total_bytes > @max_total_bytes ->
        {:error, :invalid_total_bytes}

      not is_binary(total_sha) or not Regex.match?(@sha256_regex, String.downcase(total_sha)) ->
        {:error, :invalid_total_sha256}

      not non_empty_string?(device_uid) ->
        {:error, :missing_device_uid}

      not non_empty_string?(operation) ->
        {:error, :missing_operation}

      not non_empty_string?(config_kind) ->
        {:error, :missing_config_kind}

      not non_empty_string?(vendor_syntax) ->
        {:error, :missing_vendor_syntax}

      status not in ["succeeded", "failed"] ->
        {:error, :invalid_status}

      not optional_string?(return_id) or
        not optional_string?(Map.get(chunk, "error")) or
        not optional_string?(Map.get(chunk, "host_key_sha256")) or
          not optional_string?(Map.get(chunk, "trace_redacted")) ->
        {:error, :invalid_field_type}

      true ->
        :ok
    end
  end

  defp decode_chunk_bytes(chunk) do
    case Map.get(chunk, "data_b64") do
      b64 when is_binary(b64) ->
        case Base.decode64(b64) do
          {:ok, bytes} -> {:ok, bytes}
          :error -> {:error, :invalid_base64}
        end

      _ ->
        {:error, :invalid_base64}
    end
  end

  defp merge_entry(
         nil,
         chunk,
         origin,
         total,
         total_bytes,
         total_sha,
         index,
         raw_bytes,
         ack_handle
       ) do
    handles =
      if is_nil(ack_handle), do: %{}, else: %{index => ack_handle}

    {:ok,
     %{
       meta: chunk,
       origin: origin,
       total: total,
       total_bytes: total_bytes,
       total_sha: total_sha,
       chunks: %{index => raw_bytes},
       handles: handles,
       released_handles: [],
       inserted_mono: System.monotonic_time(:millisecond)
     }}
  end

  defp merge_entry(
         entry,
         chunk,
         origin,
         total,
         total_bytes,
         total_sha,
         index,
         raw_bytes,
         ack_handle
       ) do
    {handles, released_handles} =
      cond do
        is_nil(ack_handle) ->
          {entry.handles, entry.released_handles}

        Map.get(entry.handles, index) == ack_handle ->
          {entry.handles, entry.released_handles}

        Map.has_key?(entry.handles, index) ->
          old_handle = Map.fetch!(entry.handles, index)
          {Map.put(entry.handles, index, ack_handle), [old_handle | entry.released_handles]}

        true ->
          {Map.put(entry.handles, index, ack_handle), entry.released_handles}
      end

    consistent? =
      entry.total == total and
        entry.total_bytes == total_bytes and
        entry.total_sha == total_sha and
        entry.origin == origin and
        entry.meta["device_uid"] == chunk["device_uid"] and
        entry.meta["operation"] == chunk["operation"] and
        entry.meta["config_kind"] == chunk["config_kind"] and
        entry.meta["vendor_syntax"] == chunk["vendor_syntax"] and
        entry.meta["status"] == chunk["status"]

    if consistent? do
      meta = if index == 0, do: chunk, else: entry.meta

      {:ok,
       %{
         entry
         | meta: meta,
           chunks: Map.put(entry.chunks, index, raw_bytes),
           handles: handles,
           released_handles: released_handles
       }}
    else
      {:error, :inconsistent_chunk_metadata, ordered_handles(handles, released_handles)}
    end
  end

  defp finalize_reassembly(buffer, key, entry) do
    next_buffer = Map.delete(buffer, key)
    handles = ordered_handles(entry.handles, entry.released_handles)

    reassembled =
      0..(entry.total - 1)
      |> Enum.map(&Map.fetch!(entry.chunks, &1))
      |> IO.iodata_to_binary()

    actual_hash = :sha256 |> :crypto.hash(reassembled) |> Base.encode16(case: :lower)

    cond do
      byte_size(reassembled) != entry.total_bytes ->
        {:error, :total_bytes_mismatch, next_buffer, handles}

      actual_hash != entry.total_sha ->
        {:error, :sha256_mismatch, next_buffer, handles}

      true ->
        meta = entry.meta

        result = %{
          "return_id" => Map.get(meta, "return_id"),
          "operation" => Map.get(meta, "operation"),
          "device_uid" => Map.get(meta, "device_uid"),
          "config_kind" => Map.get(meta, "config_kind"),
          "vendor_syntax" => Map.get(meta, "vendor_syntax"),
          "status" => Map.get(meta, "status"),
          "error" => Map.get(meta, "error"),
          "host_key_sha256" => Map.get(meta, "host_key_sha256"),
          "trace_redacted" => Map.get(meta, "trace_redacted") || "",
          "body" => reassembled,
          "attested_agent_id" => entry.origin && entry.origin.agent_id,
          "attested_addon_instance" => entry.origin && entry.origin.addon_instance
        }

        {:ok, result, next_buffer, handles}
    end
  end

  defp buffered_frame_count(chunks) when is_map(chunks) do
    Enum.reduce(chunks, 0, fn {_k, entry}, acc -> acc + map_size(entry.handles) end)
  end

  defp drain_released_handles(chunks) when is_map(chunks) do
    Enum.reduce(chunks, {%{}, []}, fn {key, entry}, {acc, released} ->
      case Map.get(entry, :released_handles, []) do
        [] -> {Map.put(acc, key, entry), released}
        list -> {Map.put(acc, key, %{entry | released_handles: []}), Enum.reverse(list) ++ released}
      end
    end)
  end

  defp maybe_evict_for_budget(chunks, chunk, origin) do
    key = chunk_key(chunk, origin)

    if Map.has_key?(chunks, key) or buffered_frame_count(chunks) < @max_buffered_frames do
      {chunks, []}
    else
      case Enum.min_by(chunks, fn {_k, entry} -> entry.inserted_mono end, fn -> nil end) do
        nil ->
          {chunks, []}

        {oldest_key, oldest_entry} ->
          evicted = ordered_handles(oldest_entry.handles, oldest_entry.released_handles)
          {Map.delete(chunks, oldest_key), evicted}
      end
    end
  end

  defp ordered_handles(handles_map, dup_handles) do
    primary =
      handles_map
      |> Enum.sort_by(fn {idx, _handle} -> idx end)
      |> Enum.map(fn {_idx, handle} -> handle end)

    primary ++ Enum.reverse(dup_handles)
  end

  defp chunk_key(chunk, origin) do
    {
      origin && origin.agent_id,
      origin && origin.addon_instance,
      Map.get(chunk, "return_id") || "",
      Map.get(chunk, "device_uid") || "",
      String.downcase(Map.get(chunk, "total_sha256") || "")
    }
  end

  defp header(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn {k, v} ->
      if is_binary(k) and String.downcase(k, :ascii) == name do
        val = List.first(List.wrap(v))
        if is_binary(val), do: String.trim(val)
      end
    end)
  end

  defp header(_, _), do: nil

  defp non_empty_string?(v), do: is_binary(v) and String.trim(v) != ""
  defp optional_string?(nil), do: true
  defp optional_string?(v), do: is_binary(v)

  defp ack_all(nil, _handles, _signal), do: :ok

  defp ack_all(conn, handles, signal) do
    Enum.each(handles, fn
      reply_to when is_binary(reply_to) and reply_to != "" ->
        _ = Gnat.pub(conn, reply_to, signal)

      _ ->
        :ok
    end)
  end
end
