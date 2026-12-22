defmodule ServiceRadar.Camera.StreamFigures do
  @moduledoc """
  Picture size and bitrate of a camera stream, read from its `StreamProfile`.

  Vendor plugins report these figures in the profile's metadata under different
  keys. This module is the only place that knows the keys, so estimates and the
  choice of a stream use the same figures.
  """

  @type t :: %{
          width: pos_integer() | nil,
          height: pos_integer() | nil,
          pixels: pos_integer() | nil,
          bitrate_bps: pos_integer() | nil,
          bitrate_basis: :observed | :nominal | :unknown
        }

  @observed_bps [:observed_bitrate_bps, :relay_bitrate_bps]
  @observed_kbps [:observed_bitrate_kbps, :relay_bitrate_kbps]
  # `bitrate` is what UniFi Protect reports, in bits per second.
  @nominal_bps [:nominal_bitrate_bps, :bitrate_bps, :target_bitrate_bps, :bitrate]
  @nominal_kbps [:nominal_bitrate_kbps, :bitrate_kbps, :target_bitrate_kbps]

  @doc """
  Reads the figures of a `StreamProfile`, or of a map with the same keys or a
  `metadata` map. A figure that is missing or not positive is `nil`.
  """
  @spec read(map() | nil) :: t()
  def read(nil), do: read(%{})

  def read(profile) when is_map(profile) do
    reported = reported(profile)
    width = positive(reported, :width)
    height = positive(reported, :height)
    {bitrate_bps, basis} = bitrate(reported)

    %{
      width: width,
      height: height,
      pixels: if(width && height, do: width * height),
      bitrate_bps: bitrate_bps,
      bitrate_basis: basis
    }
  end

  defp reported(profile) do
    case fetch(profile, :metadata) do
      %{} = metadata -> Map.merge(metadata, profile)
      _ -> profile
    end
  end

  defp bitrate(reported) do
    observed = first(reported, @observed_bps, 1) || first(reported, @observed_kbps, 1_000)
    nominal = first(reported, @nominal_bps, 1) || first(reported, @nominal_kbps, 1_000)

    cond do
      observed -> {observed, :observed}
      nominal -> {nominal, :nominal}
      true -> {nil, :unknown}
    end
  end

  defp first(reported, keys, factor) do
    Enum.find_value(keys, fn key ->
      value = positive(reported, key)
      value && value * factor
    end)
  end

  defp positive(reported, key) do
    case fetch(reported, key) do
      value when is_integer(value) and value > 0 -> value
      value when is_binary(value) -> positive_text(value)
      _ -> nil
    end
  end

  defp positive_text(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} when number > 0 -> number
      _ -> nil
    end
  end

  defp fetch(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
