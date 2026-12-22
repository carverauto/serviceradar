defmodule ServiceRadarCoreElx.CameraRecording.ClockMapping do
  @moduledoc """
  Validates optional camera-reported UTC timestamps carried by admitted media
  units and projects them into the immutable block `clock["utc_mapping"]` map
  (or `"unknown"` when absent, stale, skewed, or too uncertain).
  """

  @default_max_skew_us 60_000_000
  @default_max_uncertainty_us 500_000
  @max_ticks 9_223_372_036_854_775_807

  @doc """
  Builds the block `clock["utc_mapping"]` value from the first admitted access
  unit of a block.

  Returns `%{"origin_media_ticks" => pts, "origin_utc_usec" => utc, "uncertainty_usec" => unc}`
  only when the unit carries a plausible bounded camera UTC timestamp within the
  configured skew and uncertainty limits; returns `"unknown"` otherwise.
  """
  @spec from_unit(map(), keyword()) :: map() | String.t()
  def from_unit(unit, opts \\ [])

  def from_unit(
        %{
          pts: pts,
          admitted_at_us: admitted_at_us,
          camera_utc_usec: camera_utc_usec,
          camera_utc_uncertainty_usec: uncertainty_usec
        },
        opts
      )
      when is_integer(pts) and pts in 0..@max_ticks and is_integer(admitted_at_us) and is_integer(camera_utc_usec) and
             is_integer(uncertainty_usec) and uncertainty_usec >= 0 do
    max_skew_us = Keyword.get(opts, :max_skew_us, @default_max_skew_us)
    max_uncertainty_us = Keyword.get(opts, :max_uncertainty_us, @default_max_uncertainty_us)

    if uncertainty_usec <= max_uncertainty_us and abs(camera_utc_usec - admitted_at_us) <= max_skew_us do
      %{
        "origin_media_ticks" => pts,
        "origin_utc_usec" => camera_utc_usec,
        "uncertainty_usec" => uncertainty_usec
      }
    else
      "unknown"
    end
  end

  def from_unit(_unit, _opts), do: "unknown"
end
