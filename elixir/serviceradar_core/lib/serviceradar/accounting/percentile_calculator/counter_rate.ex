defmodule ServiceRadar.Accounting.PercentileCalculator.CounterRate do
  @moduledoc """
  Cumulative SNMP counter rate derivation with elapsed-time scaling, 32/64-bit
  wrap plausibility checks, and reset-anchor discontinuity suppression.
  """

  @counter_modulus_32 4_294_967_296
  @counter_modulus_64 18_446_744_073_709_551_616

  @spec counter_rate(number(), number(), number(), keyword()) :: float() | nil
  def counter_rate(current, previous, elapsed_seconds, opts \\ [])
      when is_number(current) and is_number(previous) and is_number(elapsed_seconds) do
    prev_anchor = Keyword.get(opts, :previous_reset_anchor)
    cur_anchor = Keyword.get(opts, :reset_anchor)

    if elapsed_seconds <= 0 or current < 0 or previous < 0 or
         reset_anchor_changed?(prev_anchor, cur_anchor) do
      nil
    else
      width = Keyword.get(opts, :counter_width)
      max_rate = Keyword.get(opts, :max_rate_per_second)
      scale = Keyword.get(opts, :scale) || 1.0
      rate = derive_unscaled_rate(current, previous, elapsed_seconds * 1.0, width, max_rate)
      if is_number(rate), do: rate * scale
    end
  end

  def derive_in_memory_counter_rates([]), do: []

  def derive_in_memory_counter_rates(samples) do
    in_rows =
      samples
      |> Enum.filter(&is_number(Map.get(&1, :in_octets)))
      |> derive_directional_counter_series(:in_octets, :in_bps)

    out_rows =
      samples
      |> Enum.filter(&is_number(Map.get(&1, :out_octets)))
      |> derive_directional_counter_series(:out_octets, :out_bps)

    in_rows ++ out_rows
  end

  defp derive_directional_counter_series(rows, counter_key, rate_key) do
    rows
    |> Enum.group_by(& &1.port_key)
    |> Enum.flat_map(fn {_port_key, port_rows} ->
      sorted = Enum.sort_by(port_rows, & &1._unix_us)

      {rated, _prev, _known_anchor} =
        Enum.reduce(sorted, {[], nil, nil}, fn cur, {acc, prev, prev_known_anchor} ->
          cur_anchor = sample_reset_anchor(cur)
          next_known_anchor = cur_anchor || prev_known_anchor

          next_acc =
            if prev do
              elapsed_ms = div(cur._unix_us - prev._unix_us, 1_000)
              elapsed = elapsed_ms / 1000.0

              case counter_rate(Map.get(cur, counter_key), Map.get(prev, counter_key), elapsed,
                     counter_width: Map.get(cur, :counter_width),
                     scale: Map.get(cur, :scale),
                     max_rate_per_second: Map.get(cur, :max_rate_per_second),
                     reset_anchor: cur_anchor,
                     previous_reset_anchor: prev_known_anchor
                   ) do
                nil ->
                  acc

                octets_per_sec ->
                  [
                    Map.put(
                      %{
                        timestamp: cur.timestamp,
                        _unix: cur._unix,
                        _unix_us: cur._unix_us,
                        port_key: cur.port_key
                      },
                      rate_key,
                      octets_per_sec * 8.0
                    )
                    | acc
                  ]
              end
            else
              acc
            end

          {next_acc, cur, next_known_anchor}
        end)

      Enum.reverse(rated)
    end)
  end

  defp reset_anchor_changed?(prev_anchor, cur_anchor) do
    cur = normalize_anchor(cur_anchor)
    prev = normalize_anchor(prev_anchor)

    cond do
      is_nil(cur) -> false
      String.downcase(cur) in ["reconnect", "gap", "reset", "true", "1"] -> true
      not is_nil(prev) and cur != prev -> true
      true -> false
    end
  end

  defp normalize_anchor(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_anchor(_), do: nil

  defp sample_reset_anchor(sample) do
    normalize_anchor(
      Map.get(sample, :reset_anchor) ||
        case Map.get(sample, :metadata) do
          %{} = meta -> Map.get(meta, "reset_anchor") || Map.get(meta, :reset_anchor)
          _ -> nil
        end
    )
  end

  defp derive_unscaled_rate(cur, prev, elapsed, width, max_rate) do
    cond do
      cur >= prev ->
        rate = (cur - prev) / elapsed
        if is_nil(max_rate) or rate <= max_rate, do: rate

      width == 64 and is_number(max_rate) ->
        wrapped = (@counter_modulus_64 - prev + cur) / elapsed
        if wrapped <= max_rate, do: wrapped

      width == 32 ->
        wrapped = (@counter_modulus_32 - prev + cur) / elapsed
        ceiling = if is_number(max_rate), do: max_rate, else: @counter_modulus_32 * 1.0
        if wrapped <= ceiling, do: wrapped

      is_nil(width) and prev < @counter_modulus_32 ->
        wrapped = (@counter_modulus_32 - prev + cur) / elapsed
        ceiling = if is_number(max_rate), do: max_rate, else: @counter_modulus_32 * 1.0
        if wrapped <= ceiling, do: wrapped

      true ->
        nil
    end
  end
end
