defmodule ServiceRadarCoreElx.CameraRelay.GopCache do
  @moduledoc """
  The latest H.264 parameter sets and the GOP that started at the most recent
  IDR, kept so a viewer that joins a running relay can decode a picture at once.

  Accepts whole access units and single NAL units. Memory is bounded by
  `max_gop_buffers` and `max_gop_bytes`; a GOP longer than that keeps its start
  and is reported by `truncated?/1`.
  """

  alias Membrane.Buffer

  @nal_type_idr 5
  @nal_type_sps 7
  @nal_type_pps 8

  @default_max_gop_buffers 150
  @default_max_gop_bytes 4 * 1024 * 1024

  defstruct max_gop_buffers: @default_max_gop_buffers,
            max_gop_bytes: @default_max_gop_bytes,
            latest_sps: nil,
            latest_pps: nil,
            gop_sps: nil,
            gop_pps: nil,
            gop_buffers_rev: [],
            gop_count: 0,
            idr_count: 0,
            gop_bytes: 0,
            gop_truncated?: false,
            in_idr_au?: false,
            idr_pts: nil,
            gop_id: 0,
            keyframe_interval: nil

  def default_max_gop_buffers, do: @default_max_gop_buffers
  def default_max_gop_bytes, do: @default_max_gop_bytes

  @doc "Whether live buffers no longer follow the cached ones without a gap."
  def truncated?(cache), do: cache.gop_truncated?

  @doc "Whether no GOP is cached."
  def empty?(cache), do: cache.gop_count == 0

  @doc "Time between the last two IDRs in the stream's own time unit; nil until it is known."
  def keyframe_interval(cache), do: cache.keyframe_interval

  @doc "Caches one buffer in stream order."
  def put(state, %Buffer{} = buffer) do
    types = nal_unit_types(buffer)

    cond do
      @nal_type_idr in types ->
        cache_idr_buffer(state, buffer, types)

      @nal_type_sps in types and @nal_type_pps in types ->
        %{state | latest_sps: buffer, latest_pps: nil}

      @nal_type_sps in types ->
        %{state | latest_sps: buffer}

      @nal_type_pps in types ->
        %{state | latest_pps: buffer}

      true ->
        cache_non_idr_buffer(state, buffer)
    end
  end

  defp cache_idr_buffer(state, %Buffer{} = buffer, types) do
    continuation_idr? =
      state.in_idr_au? and state.gop_count > 0 and buffer.pts != nil and buffer.pts == state.idr_pts

    if continuation_idr? do
      appended = append_to_gop(state, buffer, not end_access_unit?(buffer))
      %{appended | idr_count: state.idr_count + appended.gop_count - state.gop_count}
    else
      start_new_gop(state, buffer, types)
    end
  end

  defp start_new_gop(state, %Buffer{} = buffer, types) do
    state = %{state | gop_id: state.gop_id + 1, keyframe_interval: interval(state.idr_pts, buffer.pts)}
    size = byte_size(buffer.payload)
    has_inline_sps? = @nal_type_sps in types
    has_inline_pps? = @nal_type_pps in types

    if size <= state.max_gop_bytes do
      %{
        state
        | gop_sps: if(has_inline_sps?, do: nil, else: state.latest_sps),
          gop_pps: if(has_inline_pps?, do: nil, else: state.latest_pps),
          gop_buffers_rev: [buffer],
          gop_count: 1,
          idr_count: 1,
          gop_bytes: size,
          gop_truncated?: false,
          in_idr_au?: not end_access_unit?(buffer),
          idr_pts: buffer.pts
      }
    else
      %{
        state
        | gop_sps: nil,
          gop_pps: nil,
          gop_buffers_rev: [],
          gop_count: 0,
          idr_count: 0,
          gop_bytes: 0,
          gop_truncated?: true,
          in_idr_au?: false,
          idr_pts: buffer.pts
      }
    end
  end

  # A clock that jumped back or restarted says nothing about the interval.
  defp interval(previous, pts) when is_integer(previous) and is_integer(pts) and pts > previous, do: pts - previous
  defp interval(_previous, _pts), do: nil

  defp cache_non_idr_buffer(%{gop_count: 0} = state, _buffer), do: state
  defp cache_non_idr_buffer(%{gop_truncated?: true} = state, _buffer), do: state

  defp cache_non_idr_buffer(state, %Buffer{} = buffer) do
    append_to_gop(state, buffer, false)
  end

  defp append_to_gop(%{gop_truncated?: true} = state, _buffer, in_idr_au?) do
    %{state | in_idr_au?: in_idr_au?}
  end

  defp append_to_gop(state, %Buffer{} = buffer, in_idr_au?) do
    size = byte_size(buffer.payload)

    if state.gop_count + 1 <= state.max_gop_buffers and state.gop_bytes + size <= state.max_gop_bytes do
      %{
        state
        | gop_buffers_rev: [buffer | state.gop_buffers_rev],
          gop_count: state.gop_count + 1,
          gop_bytes: state.gop_bytes + size,
          in_idr_au?: in_idr_au?
      }
    else
      %{state | gop_truncated?: true, in_idr_au?: false}
    end
  end

  @doc "The buffers a joining viewer decodes first, oldest first; empty before the first keyframe."
  def burst(state), do: with_parameter_sets(state, Enum.reverse(state.gop_buffers_rev))

  @doc "The start of `burst/1`: the keyframe alone, without the pictures after it."
  def keyframe(state) do
    with_parameter_sets(state, state.gop_buffers_rev |> Enum.reverse() |> Enum.take(state.idr_count))
  end

  defp with_parameter_sets(_state, []), do: []

  defp with_parameter_sets(state, [first_idr | _] = gop_buffers) do
    prefix =
      [state.gop_sps, state.gop_pps]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&align_parameter_set(&1, first_idr))

    prefix ++ gop_buffers
  end

  defp align_parameter_set(%Buffer{} = param_buffer, %Buffer{} = idr_buffer) do
    metadata =
      Map.update(param_buffer.metadata || %{}, :h264, %{end_access_unit: false}, fn
        h264 when is_map(h264) -> Map.put(h264, :end_access_unit, false)
        _other -> %{end_access_unit: false}
      end)

    %{
      param_buffer
      | pts: idr_buffer.pts,
        dts: idr_buffer.dts,
        metadata: metadata
    }
  end

  defp end_access_unit?(%Buffer{metadata: %{h264: %{end_access_unit: false}}}), do: false
  defp end_access_unit?(_buffer), do: true

  defp nal_unit_types(%Buffer{payload: payload, metadata: %{payload_format: "nalu"}}) when is_binary(payload) do
    case payload do
      <<0, 0, 0, 1, header, _rest::binary>> -> [Bitwise.band(header, 0x1F)]
      <<0, 0, 1, header, _rest::binary>> -> [Bitwise.band(header, 0x1F)]
      _other -> []
    end
  end

  defp nal_unit_types(%Buffer{payload: payload}) when is_binary(payload) do
    total_size = byte_size(payload)

    payload
    |> :binary.matches(<<0, 0, 1>>)
    |> Enum.reduce([], fn {pos, 3}, acc ->
      header_pos = pos + 3

      if header_pos < total_size do
        [Bitwise.band(:binary.at(payload, header_pos), 0x1F) | acc]
      else
        acc
      end
    end)
    |> Enum.reverse()
  end

  defp nal_unit_types(_buffer), do: []
end
