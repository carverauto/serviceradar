defmodule ServiceRadarWebNG.Geo.GeocoderTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Geo.Geocoder

  @moduletag :db_free

  test "short queries return empty suggestions without making HTTP requests" do
    http_get = fn _url, _headers -> flunk("unexpected outbound request") end

    assert {:ok, []} = Geocoder.suggest("", http_get: http_get)
    assert {:ok, []} = Geocoder.suggest("  ab ", http_get: http_get)
    assert {:ok, []} = Geocoder.suggest(nil, http_get: http_get)
  end

  test "uses Mapbox Geocoding v6 when Mapbox is enabled with an access token" do
    parent = self()

    http_get = fn url, headers ->
      send(parent, {:req, url, headers})

      {:ok,
       %Req.Response{
         status: 200,
         body: %{
           "features" => [
             %{
               "geometry" => %{"coordinates" => [-0.0021, 51.5117]},
               "properties" => %{
                 "name" => "Telehouse North",
                 "full_address" => "14 Coriander Avenue, London E14 2AA, United Kingdom"
               }
             },
             %{
               "geometry" => nil,
               "properties" => %{
                 "name_preferred" => "Dublin Campus",
                 "coordinates" => %{"latitude" => 53.3498, "longitude" => -6.2603}
               }
             },
             %{
               "geometry" => %{"coordinates" => [0.0, 0.0]},
               "properties" => %{"name" => "Null Island"}
             }
           ]
         }
       }}
    end

    assert {:ok, suggestions} =
             Geocoder.suggest("Telehouse London",
               mapbox: %{enabled: true, access_token: "pk.synthetic-token"},
               http_get: http_get
             )

    assert_received {:req, url, _headers}
    assert url =~ "https://api.mapbox.com/search/geocode/v6/forward?"
    assert url =~ "autocomplete=true"
    assert url =~ "limit=5"
    assert url =~ "access_token=pk.synthetic-token"

    assert suggestions == [
             %{
               label: "14 Coriander Avenue, London E14 2AA, United Kingdom",
               site_name: "Telehouse North",
               latitude: 51.5117,
               longitude: -0.0021,
               provider: "mapbox"
             },
             %{
               label: "Dublin Campus",
               site_name: "Dublin Campus",
               latitude: 53.3498,
               longitude: -6.2603,
               provider: "mapbox"
             }
           ]
  end

  test "falls back to Nominatim when Mapbox is disabled or has no token" do
    parent = self()

    http_get = fn url, headers ->
      send(parent, {:req, url, headers})

      {:ok,
       %Req.Response{
         status: 200,
         body: [
           %{
             "name" => "Example Data Center",
             "display_name" => "Example Data Center, 100 Main St, Springfield, US",
             "lat" => "39.781721",
             "lon" => "-89.650148"
           },
           %{
             "name" => "",
             "display_name" => "200 Oak Ave, Portland, US",
             "lat" => "45.5152",
             "lon" => "-122.6784"
           },
           %{
             "name" => "Bad Coords",
             "display_name" => "Invalid",
             "lat" => "999",
             "lon" => "0"
           }
         ]
       }}
    end

    assert {:ok, suggestions} =
             Geocoder.suggest("Example Data Center",
               mapbox: %{enabled: false, access_token: ""},
               http_get: http_get
             )

    assert_received {:req, url, headers}
    assert url =~ "https://nominatim.openstreetmap.org/search?"
    assert url =~ "format=jsonv2"
    assert url =~ "limit=5"
    assert {"user-agent", "ServiceRadar/1.0"} in headers

    assert suggestions == [
             %{
               label: "Example Data Center, 100 Main St, Springfield, US",
               site_name: "Example Data Center",
               latitude: 39.781721,
               longitude: -89.650148,
               provider: "nominatim"
             },
             %{
               label: "200 Oak Ave, Portland, US",
               site_name: "200 Oak Ave",
               latitude: 45.5152,
               longitude: -122.6784,
               provider: "nominatim"
             }
           ]
  end

  test "maps upstream HTTP and transport failures cleanly" do
    assert {:error, :rate_limited} =
             Geocoder.suggest("Springfield",
               mapbox: %{},
               http_get: fn _, _ -> {:ok, %Req.Response{status: 429, body: ""}} end
             )

    assert {:error, :upstream_error} =
             Geocoder.suggest("Springfield",
               mapbox: %{},
               http_get: fn _, _ -> {:ok, %Req.Response{status: 503, body: ""}} end
             )

    assert {:error, :timeout} =
             Geocoder.suggest("Springfield",
               mapbox: %{},
               http_get: fn _, _ -> {:error, :timeout} end
             )

    assert {:error, :upstream_error} =
             Geocoder.suggest("Springfield",
               mapbox: %{},
               http_get: fn _, _ -> raise "boom" end
             )
  end
end
