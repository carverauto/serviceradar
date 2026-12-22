defmodule ServiceRadar.Camera.PtzCapabilities do
  @moduledoc """
  What a camera can be told to do, as its discovering plugin reports it in a
  descriptor's `ptz` object and `camera_sources.ptz_capabilities` stores it
  (OpenSpec `add-camera-ptz-control`, design D1).

  A stored value holds the booleans `pan_tilt`, `zoom` and `presets`, at least one
  of them true. Null means the camera is not PTZ or its plugin has not reported on
  it, as for every camera discovered before the plugin upgrade. Both read as not
  PTZ, so such a camera keeps its detection zones until an inventory run reports
  it as PTZ, and the zones it has saved are not deleted then.
  """

  @keys ~w(pan_tilt zoom presets)

  @type t :: %{String.t() => boolean()}

  @doc """
  Reads a descriptor's `ptz` value.

  A report carries all three booleans. `{:ok, nil}` says the plugin reports the
  camera as not PTZ, which clears a stored value. `:error` is a missing, partial
  or malformed report, which leaves it as it is, so one
  failed read of a camera does not turn a PTZ camera into a fixed one.
  """
  @spec parse(term()) :: {:ok, t() | nil} | :error
  def parse(%{"pan_tilt" => pan_tilt, "zoom" => zoom, "presets" => presets} = reported)
      when is_boolean(pan_tilt) and is_boolean(zoom) and is_boolean(presets) do
    if pan_tilt or zoom or presets, do: {:ok, Map.take(reported, @keys)}, else: {:ok, nil}
  end

  def parse(_reported), do: :error

  @doc "Whether a camera source can change its view."
  @spec ptz?(map() | nil) :: boolean()
  def ptz?(%{ptz_capabilities: %{} = capabilities}),
    do: Enum.any?(@keys, &(capabilities[&1] == true))

  def ptz?(_source), do: false
end
