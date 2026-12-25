defmodule ServiceRadarWebNG.Dashboards.MapTileSource do
  @moduledoc "The settings that hold the raster tile source for mobile maps and web dashboard fallback maps."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Integrations.MapboxSettings

  require Logger

  @doc """
  The saved settings, or nil. A failed read is nil too, and logged: maps then
  draw their outline basemap, which is better than no dashboard.

  Reads as the system because not every role that opens a dashboard may read the
  settings. Callers give the viewer only the tile source.
  """
  @spec read() :: MapboxSettings.t() | nil
  def read do
    case MapboxSettings.get_settings(actor: SystemActor.system(:mobile_dashboard), not_found_error?: false) do
      {:ok, settings} -> settings
      {:error, error} -> unreadable(error)
    end
  rescue
    error -> unreadable(error)
  end

  defp unreadable(error) do
    Logger.warning("Map tile source could not be read: #{Exception.message(error)}")
    nil
  end

  @doc """
  Validated `https://host[:port]` origins extracted from the saved tile URLs.

  Returns `[]` when no light tile URL is configured or when a URL is invalid.
  """
  @spec origins(MapboxSettings.t() | nil) :: [String.t()]
  def origins(%MapboxSettings{tile_url_light: light, tile_url_dark: dark}) do
    case origin(light) do
      nil ->
        []

      light_origin ->
        [light_origin, origin(dark)]
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.sort()
    end
  end

  def origins(_settings), do: []

  defp origin(url) when is_binary(url) do
    url = String.trim(url)

    case url |> String.replace("{", "%7B") |> String.replace("}", "%7D") |> URI.new() do
      {:ok, %URI{scheme: "https", userinfo: nil, host: host, port: port}}
      when is_binary(host) and port in 1..65_535 ->
        if host != "" and host =~ ~r/\A[A-Za-z0-9._:-]+\z/ do
          formatted_host = if String.contains?(host, ":"), do: "[#{host}]", else: host
          if port == 443, do: "https://#{formatted_host}", else: "https://#{formatted_host}:#{port}"
        end

      _other ->
        nil
    end
  end

  defp origin(_url), do: nil
end
