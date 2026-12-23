defmodule ServiceRadarWebNGWeb.CameraTileProfile do
  @moduledoc """
  Picks the stream profile for a camera tile of a given pixel size: the smallest
  relay-eligible profile that fills the tile without being scaled up.

  A tile shows the whole picture inside itself, so a profile fills it once either
  side reaches the tile's. Vendors that report a profile's resolution store it in
  the profile's metadata. When none is large enough the largest is used, and when
  none has a known resolution the choice goes by the profile's name.
  """

  alias ServiceRadar.Camera.Source
  alias ServiceRadarWebNGWeb.CameraMultiview

  @type tile :: %{width: pos_integer(), height: pos_integer()}

  @doc "The profile id for one tile of the camera, read as the viewer."
  @spec resolve(term(), String.t(), tile()) :: {:ok, String.t()} | {:error, term()}
  def resolve(scope, camera_source_id, tile) do
    case Source.get_by_id(camera_source_id, load: [:stream_profiles], scope: scope, not_found_error?: false) do
      {:ok, nil} ->
        {:error, :not_found}

      {:ok, source} ->
        case choose(source.stream_profiles, tile) do
          nil -> {:error, "No relay-capable stream profile"}
          profile -> {:ok, profile.id}
        end

      {:error, _} = error ->
        error
    end
  end

  @spec choose([map()], tile()) :: map() | nil
  def choose(profiles, tile) do
    sized = for %{relay_eligible: true} = profile <- profiles, size = size(profile), do: {profile, size}
    {covering, smaller} = Enum.split_with(sized, fn {_profile, size} -> covers?(size, tile) end)

    cond do
      covering != [] -> covering |> Enum.min_by(&area/1) |> elem(0)
      smaller != [] -> smaller |> Enum.max_by(&area/1) |> elem(0)
      true -> CameraMultiview.select_profile_for_quality(profiles, "auto")
    end
  end

  defp size(%{metadata: %{"width" => width, "height" => height}})
       when is_integer(width) and width > 0 and is_integer(height) and height > 0, do: {width, height}

  defp size(_profile), do: nil

  defp covers?({width, height}, tile), do: width >= tile.width or height >= tile.height
  defp area({_profile, {width, height}}), do: width * height
end
