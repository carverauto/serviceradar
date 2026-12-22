defmodule ServiceRadarNVR.IngestStream do
  @moduledoc false

  import Plug.Conn, only: [read_body: 2]

  alias ServiceRadarRecordingMetadata.Descriptor

  @max_header_bytes 1024
  @max_request_bytes 67_108_864
  @max_unit_bytes 1_048_576
  @default_read_timeout_ms 25_000

  def max_header_bytes, do: @max_header_bytes

  def new(conn, read_timeout_ms \\ @default_read_timeout_ms) do
    %{conn: conn, buffer: <<>>, eof?: false, bytes: 0, read_timeout_ms: read_timeout_ms}
  end

  def header(stream, config) do
    with {:ok, <<length::32>>, stream} <- take(stream, 4),
         true <- length in 1..@max_header_bytes,
         {:ok, bytes, stream} <- take(stream, length),
         {:ok, identity, clock} <- decode_header(bytes, config) do
      {:ok, identity, clock, stream}
    else
      _ -> {:error, :invalid_ingest_header}
    end
  end

  @doc "The identity and clock of one canonical block header bound to this member's storage and generation."
  def decode_header(bytes, config) when is_binary(bytes) and byte_size(bytes) in 1..@max_header_bytes do
    with {:ok, header} when is_map(header) <- Jason.decode(bytes),
         {:ok, ^bytes} <- ServiceRadarRecordingMetadata.CanonicalJSON.encode(header),
         %{
           "version" => 1,
           "storage_id" => storage,
           "recovery_generation" => generation,
           "identity" => identity,
           "clock_epoch" => clock_epoch
         } <- header,
         {:ok, json_mapping, runtime_mapping} <- parse_header_utc_mapping(header),
         true <- storage == config.storage_id and generation == config.recovery_gate.generation,
         true <- is_map(identity) and not Map.has_key?(identity, "clock"),
         true <- Descriptor.valid_identity?(Map.put(identity, "clock", clock_json(clock_epoch, json_mapping))) do
      identity = %{
        source_id: identity["source_id"],
        profile: identity["profile"],
        recorder_epoch: identity["recorder_epoch"],
        block_sequence: identity["block_sequence"]
      }

      clock = %{
        clock_epoch: clock_epoch,
        timebase: 90_000,
        dts_source: :pts_no_reordering,
        utc_mapping: runtime_mapping
      }

      {:ok, identity, clock}
    else
      _ -> {:error, :invalid_ingest_header}
    end
  end

  def decode_header(_bytes, _config), do: {:error, :invalid_ingest_header}

  def next(stream) do
    with {:ok, <<length::32>>, stream} <- take(stream, 4) do
      unit(length, stream)
    end
  end

  defp unit(0, stream) do
    case take(stream, 1) do
      {:error, :end_of_body, %{buffer: <<>>} = stream} -> {:done, stream}
      _ -> {:error, :invalid_ingest_end}
    end
  end

  defp unit(length, stream) when length in 1..@max_unit_bytes do
    with {:ok, <<sequence::64, pts::64, dts::64>>, stream} <- take(stream, 24),
         {:ok, payload, stream} <- take(stream, length) do
      {:ok, %{sequence: sequence, pts: pts, dts: dts, payload: payload, codec: "h264", payload_format: "annexb"}, stream}
    end
  end

  defp unit(_, _), do: {:error, :invalid_ingest_unit}

  defp parse_header_utc_mapping(header) when map_size(header) == 5 and not is_map_key(header, "utc_mapping") do
    {:ok, "unknown", :unknown}
  end

  defp parse_header_utc_mapping(%{
         "utc_mapping" =>
           %{
             "origin_media_ticks" => media,
             "origin_utc_usec" => utc,
             "uncertainty_usec" => uncertainty
           } = mapping
       } = header)
       when map_size(header) == 6 and map_size(mapping) == 3 do
    {:ok, mapping, %{origin_media_ticks: media, origin_utc_usec: utc, uncertainty_usec: uncertainty}}
  end

  defp parse_header_utc_mapping(_header), do: :error

  defp clock_json(clock_epoch, utc_mapping),
    do: %{
      "clock_epoch" => clock_epoch,
      "timebase" => 90_000,
      "dts_source" => "pts_no_reordering",
      "utc_mapping" => utc_mapping
    }

  defp take(%{buffer: bytes} = stream, count) when byte_size(bytes) >= count do
    <<result::binary-size(^count), rest::binary>> = bytes
    {:ok, result, %{stream | buffer: rest}}
  end

  defp take(%{eof?: true} = stream, _count), do: {:error, :end_of_body, stream}

  defp take(stream, count) do
    opts = [length: count - byte_size(stream.buffer), read_length: 65_536, read_timeout: stream.read_timeout_ms]

    try do
      case read_body(stream.conn, opts) do
        {status, bytes, conn} when status in [:ok, :more] and stream.bytes + byte_size(bytes) <= @max_request_bytes ->
          take(
            %{
              stream
              | conn: conn,
                buffer: stream.buffer <> bytes,
                bytes: stream.bytes + byte_size(bytes),
                eof?: status == :ok
            },
            count
          )

        _ ->
          {:error, :ingest_read_failed}
      end
    rescue
      error in Bandit.HTTPError ->
        if error.plug_status == :request_timeout,
          do: {:error, :ingest_read_timeout},
          else: {:error, :ingest_read_failed}
    end
  end
end
