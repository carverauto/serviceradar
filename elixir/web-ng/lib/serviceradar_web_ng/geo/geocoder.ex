defmodule ServiceRadarWebNG.Geo.Geocoder do
  @moduledoc """
  Shared forward-geocoding service for address search and autocomplete.

  Uses Mapbox Geocoding v6 when Mapbox is enabled with an access token, and
  falls back to OpenStreetMap Nominatim otherwise. All outbound HTTP traffic
  goes through `ServiceRadar.HTTP.EgressClient` so egress proxy policies,
  timeouts, and response-size ceilings are enforced consistently across
  LiveView and HTTP/JSON API callers.
  """

  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadar.Integrations.MapboxSettings

  @min_query_length 3
  @max_query_length 200
  @max_results 5
  @request_timeout_ms 4_000
  @max_response_bytes 262_144
  @mapbox_endpoint "https://api.mapbox.com/search/geocode/v6/forward"
  @nominatim_endpoint "https://nominatim.openstreetmap.org/search"
  @user_agent "ServiceRadar/1.0"

  @type suggestion :: %{
          label: String.t(),
          site_name: String.t() | nil,
          latitude: float(),
          longitude: float(),
          provider: String.t()
        }

  @spec suggest(term(), keyword()) ::
          {:ok, [suggestion()]} | {:error, :rate_limited | :timeout | :upstream_error}
  def suggest(query, opts \\ [])

  def suggest(query, opts) when is_binary(query) and is_list(opts) do
    case normalize_query(query) do
      nil ->
        {:ok, []}

      trimmed ->
        mapbox = resolve_mapbox(opts)
        provider = select_provider(mapbox, Keyword.get(opts, :provider))
        http_get = resolve_http_get(opts)

        case provider do
          {:mapbox, token} -> fetch_mapbox(trimmed, token, http_get)
          :nominatim -> fetch_nominatim(trimmed, http_get)
        end
    end
  end

  def suggest(_query, _opts), do: {:ok, []}

  @spec min_query_length() :: pos_integer()
  def min_query_length, do: @min_query_length

  defp normalize_query(query) do
    trimmed =
      query
      |> String.trim()
      |> String.slice(0, @max_query_length)

    if String.length(trimmed) >= @min_query_length, do: trimmed
  end

  defp resolve_mapbox(opts) do
    case Keyword.fetch(opts, :mapbox) do
      {:ok, mapbox} when is_map(mapbox) ->
        mapbox

      _ ->
        load_mapbox_settings(Keyword.get(opts, :scope))
    end
  end

  defp load_mapbox_settings(nil), do: %{}

  defp load_mapbox_settings(scope) do
    case MapboxSettings.get_settings(scope: scope, not_found_error?: false) do
      {:ok, %MapboxSettings{} = settings} ->
        %{enabled: settings.enabled == true, access_token: settings.access_token || ""}

      _ ->
        %{}
    end
  rescue
    _ -> %{}
  end

  defp select_provider(_mapbox, :nominatim), do: :nominatim

  defp select_provider(mapbox, forced_provider) do
    token = mapbox_token(mapbox)
    enabled? = Map.get(mapbox, :enabled) == true

    cond do
      forced_provider == :mapbox and token != "" -> {:mapbox, token}
      forced_provider == :mapbox -> :nominatim
      enabled? and token != "" -> {:mapbox, token}
      true -> :nominatim
    end
  end

  defp mapbox_token(mapbox) when is_map(mapbox) do
    case Map.get(mapbox, :access_token) || Map.get(mapbox, "access_token") do
      token when is_binary(token) -> String.trim(token)
      _ -> ""
    end
  end

  defp fetch_mapbox(query, token, http_get) do
    params =
      URI.encode_query(%{
        "q" => query,
        "autocomplete" => "true",
        "limit" => Integer.to_string(@max_results),
        "access_token" => token
      })

    url = "#{@mapbox_endpoint}?#{params}"
    headers = [{"accept", "application/json"}, {"user-agent", @user_agent}]

    with {:ok, body} <- request_json(http_get, url, headers) do
      {:ok, parse_mapbox_response(body)}
    end
  end

  defp fetch_nominatim(query, http_get) do
    params =
      URI.encode_query(%{
        "format" => "jsonv2",
        "addressdetails" => "1",
        "limit" => Integer.to_string(@max_results),
        "q" => query
      })

    url = "#{@nominatim_endpoint}?#{params}"
    headers = [{"accept", "application/json"}, {"user-agent", @user_agent}]

    with {:ok, body} <- request_json(http_get, url, headers) do
      {:ok, parse_nominatim_response(body)}
    end
  end

  defp request_json(http_get, url, headers) do
    case http_get.(url, headers) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        {:ok, body}

      {:ok, %{status: 429}} ->
        {:error, :rate_limited}

      {:ok, %{status: _status}} ->
        {:error, :upstream_error}

      {:error, :timeout} ->
        {:error, :timeout}

      {:error, %Mint.TransportError{reason: :timeout}} ->
        {:error, :timeout}

      {:error, _reason} ->
        {:error, :upstream_error}
    end
  rescue
    _ -> {:error, :upstream_error}
  end

  defp default_http_get(url, headers) do
    EgressClient.fetch_json(url,
      headers: headers,
      receive_timeout: @request_timeout_ms,
      connect_timeout: @request_timeout_ms,
      max_bytes: @max_response_bytes,
      redirect: false
    )
  end

  defp resolve_http_get(opts) do
    Keyword.get(opts, :http_get) ||
      Application.get_env(:serviceradar_web_ng, :geocoder_http_get) ||
      (&default_http_get/2)
  end

  defp parse_mapbox_response(%{"features" => features}) when is_list(features) do
    features
    |> Enum.map(&parse_mapbox_feature/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.take(@max_results)
  end

  defp parse_mapbox_response(_), do: []

  defp parse_mapbox_feature(%{"properties" => props} = feature) when is_map(props) do
    label = first_present([props["full_address"], props["name_preferred"], props["name"]])
    coords = mapbox_coords(feature, props)

    with true <- is_binary(label),
         {:ok, {lat, lng}} <- coords do
      site_name =
        first_present([props["name"], props["name_preferred"], first_label_segment(label)])

      %{
        label: label,
        site_name: site_name,
        latitude: lat,
        longitude: lng,
        provider: "mapbox"
      }
    else
      _ -> nil
    end
  end

  defp parse_mapbox_feature(_), do: nil

  defp mapbox_coords(%{"geometry" => %{"coordinates" => [lng, lat]}}, _props) do
    normalize_coords(lat, lng)
  end

  defp mapbox_coords(_feature, %{"coordinates" => %{"latitude" => lat, "longitude" => lng}}) do
    normalize_coords(lat, lng)
  end

  defp mapbox_coords(_feature, _props), do: :error

  defp parse_nominatim_response(items) when is_list(items) do
    items
    |> Enum.map(&parse_nominatim_item/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.take(@max_results)
  end

  defp parse_nominatim_response(_), do: []

  defp parse_nominatim_item(%{} = item) do
    label = first_present([item["display_name"], item["name"]])

    with true <- is_binary(label),
         {:ok, {lat, lng}} <- normalize_coords(item["lat"], item["lon"]) do
      site_name = first_present([item["name"], first_label_segment(label)])

      %{
        label: label,
        site_name: site_name,
        latitude: lat,
        longitude: lng,
        provider: "nominatim"
      }
    else
      _ -> nil
    end
  end

  defp parse_nominatim_item(_), do: nil

  defp normalize_coords(lat_raw, lng_raw) do
    with {:ok, lat} <- parse_float(lat_raw),
         {:ok, lng} <- parse_float(lng_raw),
         true <- lat >= -90.0 and lat <= 90.0,
         true <- lng >= -180.0 and lng <= 180.0,
         false <- lat == 0.0 and lng == 0.0 do
      {:ok, {lat, lng}}
    else
      _ -> :error
    end
  end

  defp parse_float(v) when is_float(v), do: {:ok, v}
  defp parse_float(v) when is_integer(v), do: {:ok, v * 1.0}

  defp parse_float(v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {num, ""} -> {:ok, num}
      _ -> :error
    end
  end

  defp parse_float(_), do: :error

  defp first_present(values) do
    Enum.find_value(values, fn
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end)
  end

  defp first_label_segment(label) when is_binary(label) do
    label
    |> String.split(",", parts: 2)
    |> List.first()
  end
end
