defmodule ServiceRadar.NetworkConfig.RelayReassembler do
  @moduledoc """
  Frame validation, bounded buffering, duplicate ack-handle tracking, and
  SHA-256 / byte-length verified reassembly for `serviceradar.ncm_record.v1`
  relay chunks.
  """

  alias ServiceRadar.EventWriter.JetStreamAck

  @schema "serviceradar.ncm_record.v1"
  @max_buffered_frames 12_288
  @max_total_chunks 2048
  @max_total_bytes 64 * 1024 * 1024
  @stale_assembly_ms 120_000
  @max_assembly_lifetime_ms 300_000
  @sha256_regex ~r/\A[0-9a-f]{64}\z/

  def max_buffered_frames, do: @max_buffered_frames
  def stale_assembly_ms, do: @stale_assembly_ms
  def max_assembly_lifetime_ms, do: @max_assembly_lifetime_ms

  @spec validate_chunk(map()) :: :ok | {:error, atom()}
  def validate_chunk(%{"schema" => @schema} = chunk) do
    with :ok <- validate_chunk_frame(chunk),
         {:ok, _bytes} <- decode_chunk_bytes(chunk) do
      :ok
    end
  end

  def validate_chunk(_), do: {:error, :unsupported_schema}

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

  @spec buffered_frame_count(map()) :: non_neg_integer()
  def buffered_frame_count(chunks) when is_map(chunks) do
    Enum.reduce(chunks, 0, fn {_k, entry}, acc ->
      acc + map_size(entry.handles) + length(Map.get(entry, :dup_handles, []))
    end)
  end

  @spec drain_released_handles(map()) :: {map(), [term()]}
  def drain_released_handles(chunks) when is_map(chunks) do
    Enum.reduce(chunks, {%{}, []}, fn {key, entry}, {acc, released} ->
      case Map.get(entry, :released_handles, []) do
        [] -> {Map.put(acc, key, entry), released}
        list -> {Map.put(acc, key, %{entry | released_handles: []}), Enum.reverse(list, released)}
      end
    end)
  end

  @spec evict_stale(map(), integer()) :: {map(), [term()]}
  def evict_stale(chunks, now_mono \\ System.monotonic_time(:millisecond)) when is_map(chunks) do
    Enum.reduce(chunks, {%{}, []}, fn {key, entry}, {acc, evicted} ->
      last_activity = Map.get(entry, :last_activity_mono, entry.inserted_mono)
      idle_ms = now_mono - last_activity
      age_ms = now_mono - entry.inserted_mono

      if idle_ms >= @stale_assembly_ms or age_ms >= @max_assembly_lifetime_ms do
        handles = ordered_entry_handles(entry)
        {acc, evicted ++ handles}
      else
        {Map.put(acc, key, entry), evicted}
      end
    end)
  end

  @spec evict_for_poll_room(map(), pos_integer()) :: {map(), [term()]}
  def evict_for_poll_room(chunks, min_room \\ 64) when is_map(chunks) and min_room > 0 do
    target = max(@max_buffered_frames - min_room, 0)
    do_evict_to_target(chunks, target, [])
  end

  defp do_evict_to_target(chunks, target, acc) do
    if buffered_frame_count(chunks) <= target or map_size(chunks) == 0 do
      {chunks, acc}
    else
      {oldest_key, oldest_entry} =
        Enum.min_by(chunks, fn {_k, entry} ->
          {Map.get(entry, :last_activity_mono, entry.inserted_mono), entry.inserted_mono}
        end)

      evicted = ordered_entry_handles(oldest_entry)
      do_evict_to_target(Map.delete(chunks, oldest_key), target, acc ++ evicted)
    end
  end

  @spec maybe_evict_for_budget(map(), map(), map() | nil) :: {map(), [term()]}
  def maybe_evict_for_budget(chunks, chunk, origin) do
    key = chunk_key(chunk, origin)

    if buffered_frame_count(chunks) < @max_buffered_frames do
      {chunks, []}
    else
      candidates =
        if Map.has_key?(chunks, key) and map_size(chunks) > 1,
          do: Map.delete(chunks, key),
          else: chunks

      case Enum.min_by(
             candidates,
             fn {_k, entry} ->
               {Map.get(entry, :last_activity_mono, entry.inserted_mono), entry.inserted_mono}
             end,
             fn -> nil end
           ) do
        nil ->
          {chunks, []}

        {oldest_key, oldest_entry} ->
          evicted = ordered_entry_handles(oldest_entry)
          {Map.delete(chunks, oldest_key), evicted}
      end
    end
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
        not optional_string?(Map.get(chunk, "trace_redacted")) or
          not optional_boolean?(Map.get(chunk, "includes_implicit_defaults")) ->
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
    handles = if is_nil(ack_handle), do: %{}, else: %{index => ack_handle}

    now_mono = System.monotonic_time(:millisecond)

    {:ok,
     %{
       meta: chunk,
       origin: origin,
       total: total,
       total_bytes: total_bytes,
       total_sha: total_sha,
       chunks: %{index => raw_bytes},
       handles: handles,
       dup_handles: [],
       released_handles: [],
       inserted_mono: now_mono,
       last_activity_mono: now_mono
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
    {handles, dup_handles, released_handles} = merge_ack_handle(entry, index, ack_handle)

    consistent? =
      entry.total == total and
        entry.total_bytes == total_bytes and
        entry.total_sha == total_sha and
        entry.origin == origin and
        entry.meta["device_uid"] == chunk["device_uid"] and
        entry.meta["operation"] == chunk["operation"] and
        entry.meta["config_kind"] == chunk["config_kind"] and
        entry.meta["vendor_syntax"] == chunk["vendor_syntax"] and
        entry.meta["status"] == chunk["status"] and
        Map.get(entry.meta, "includes_implicit_defaults") == true ==
          (Map.get(chunk, "includes_implicit_defaults") == true)

    if consistent? do
      meta = if index == 0, do: chunk, else: entry.meta

      {:ok,
       %{
         entry
         | meta: meta,
           chunks: Map.put(entry.chunks, index, raw_bytes),
           handles: handles,
           dup_handles: dup_handles,
           released_handles: released_handles,
           last_activity_mono: System.monotonic_time(:millisecond)
       }}
    else
      {:error, :inconsistent_chunk_metadata,
       ordered_handles(handles, dup_handles ++ released_handles)}
    end
  end

  defp merge_ack_handle(entry, _index, nil) do
    {entry.handles, Map.get(entry, :dup_handles, []), entry.released_handles}
  end

  defp merge_ack_handle(entry, index, ack_handle) do
    dup_handles = Map.get(entry, :dup_handles, [])

    case Map.fetch(entry.handles, index) do
      {:ok, ^ack_handle} ->
        {entry.handles, dup_handles, entry.released_handles}

      {:ok, old_handle} ->
        case {JetStreamAck.parse(old_handle), JetStreamAck.parse(ack_handle)} do
          {%{stream: s, stream_sequence: seq, delivery_count: old_d},
           %{stream: s, stream_sequence: seq, delivery_count: new_d}} ->
            kept = if new_d >= old_d, do: ack_handle, else: old_handle
            {Map.put(entry.handles, index, kept), dup_handles, entry.released_handles}

          {%{stream: s, stream_sequence: old_seq}, %{stream: s, stream_sequence: new_seq}}
          when old_seq != new_seq ->
            {Map.put(entry.handles, index, ack_handle), dup_handles,
             [old_handle | entry.released_handles]}

          _ ->
            {Map.put(entry.handles, index, ack_handle), [old_handle | dup_handles],
             entry.released_handles}
        end

      :error ->
        {Map.put(entry.handles, index, ack_handle), dup_handles, entry.released_handles}
    end
  end

  defp finalize_reassembly(buffer, key, entry) do
    next_buffer = Map.delete(buffer, key)
    handles = ordered_entry_handles(entry)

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
          "includes_implicit_defaults" => Map.get(meta, "includes_implicit_defaults") == true,
          "body" => reassembled,
          "transport_used" => Map.get(meta, "transport_used"),
          "config_format" => Map.get(meta, "config_format"),
          "yang_models" => Map.get(meta, "yang_models") || [],
          "scope_paths" => Map.get(meta, "scope_paths") || [],
          "gnmi_version" => Map.get(meta, "gnmi_version"),
          "supported_encodings" => Map.get(meta, "supported_encodings") || [],
          "capabilities_json" => Map.get(meta, "capabilities_json"),
          "attested_agent_id" => entry.origin && entry.origin.agent_id,
          "attested_addon_instance" => entry.origin && entry.origin.addon_instance
        }

        {:ok, result, next_buffer, handles}
    end
  end

  defp ordered_entry_handles(entry) do
    ordered_handles(
      entry.handles,
      Map.get(entry, :dup_handles, []) ++ Map.get(entry, :released_handles, [])
    )
  end

  defp ordered_handles(handles_map, dup_handles) do
    primary =
      handles_map
      |> Enum.sort_by(fn {idx, _handle} -> idx end)
      |> Enum.map(fn {_idx, handle} -> handle end)

    primary ++ Enum.reverse(dup_handles)
  end

  defp chunk_key(chunk, origin) do
    sha =
      case Map.get(chunk, "total_sha256") do
        v when is_binary(v) -> String.downcase(v)
        _ -> ""
      end

    {
      origin && origin.agent_id,
      origin && origin.addon_instance,
      case Map.get(chunk, "return_id") do
        v when is_binary(v) -> v
        _ -> ""
      end,
      case Map.get(chunk, "device_uid") do
        v when is_binary(v) -> v
        _ -> ""
      end,
      sha
    }
  end

  defp non_empty_string?(v), do: is_binary(v) and String.trim(v) != ""
  defp optional_string?(nil), do: true
  defp optional_string?(v), do: is_binary(v)
  defp optional_boolean?(nil), do: true
  defp optional_boolean?(v), do: is_boolean(v)
end
