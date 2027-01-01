defmodule ServiceRadarWebNGWeb.Api.DeviceLocationControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3]

  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Api.DeviceLocationController
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  defmodule FakeDeviceLocationService do
    @moduledoc false

    def get(%{user: %{role: :restricted}}, _uid), do: {:error, :forbidden}
    def get(_scope, "sr:missing"), do: {:error, :not_found}

    def get(_scope, _uid) do
      {:ok,
       %{
         location: %{"type" => "Point", "coordinates" => [-122.4194, 37.7749]},
         latitude: 37.7749,
         longitude: -122.4194,
         site_code: "SFO1",
         site_name: "San Francisco POP",
         location_source: "manual",
         location_pinned: true
       }}
    end

    def update(%{user: %{role: :viewer}}, _uid, _attrs), do: {:error, :forbidden}
    def update(_scope, "sr:missing", _attrs), do: {:error, :not_found}

    def update(_scope, _uid, attrs) do
      with {:ok, {lat, lon}} <-
             DeviceLocation.validate_coordinates(Map.get(attrs, "latitude"), Map.get(attrs, "longitude")),
           {:ok, site_code} <- validate_optional_string(attrs, "site_code", :invalid_site_code),
           {:ok, site_name} <- validate_optional_string(attrs, "site_name", :invalid_site_name),
           {:ok, pinned} <- validate_pinned(Map.get(attrs, "location_pinned")) do
        {:ok,
         %{
           location: %{"type" => "Point", "coordinates" => [lon, lat]},
           latitude: lat,
           longitude: lon,
           site_code: site_code,
           site_name: site_name,
           location_source: "manual",
           location_pinned: pinned
         }}
      end
    end

    def clear(%{user: %{role: :viewer}}, _uid), do: {:error, :forbidden}
    def clear(_scope, "sr:missing"), do: {:error, :not_found}

    def clear(_scope, _uid) do
      {:ok,
       %{
         location: nil,
         latitude: nil,
         longitude: nil,
         site_code: "SFO1",
         site_name: "San Francisco POP",
         location_source: nil,
         location_pinned: false
       }}
    end

    defp validate_optional_string(attrs, key, err) do
      case Map.get(attrs, key) do
        nil -> {:ok, nil}
        val when is_binary(val) -> {:ok, String.trim(val)}
        _ -> {:error, err}
      end
    end

    defp validate_pinned(nil), do: {:ok, true}
    defp validate_pinned(val) when is_boolean(val), do: {:ok, val}
    defp validate_pinned("true"), do: {:ok, true}
    defp validate_pinned("false"), do: {:ok, false}
    defp validate_pinned(_), do: {:error, :invalid_location_pinned}
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :device_location_service)
    Application.put_env(:serviceradar_web_ng, :device_location_service, FakeDeviceLocationService)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_web_ng, :device_location_service)
      else
        Application.put_env(:serviceradar_web_ng, :device_location_service, previous)
      end
    end)

    :ok
  end

  test "router binds GET, PATCH, and DELETE /api/v1/devices/:uid/location" do
    assert %{plug: DeviceLocationController, plug_opts: :show} =
             Phoenix.Router.route_info(Router, "GET", "/api/v1/devices/sr:router-1/location", "localhost")

    assert %{plug: DeviceLocationController, plug_opts: :update} =
             Phoenix.Router.route_info(Router, "PATCH", "/api/v1/devices/sr:router-1/location", "localhost")

    assert %{plug: DeviceLocationController, plug_opts: :delete} =
             Phoenix.Router.route_info(Router, "DELETE", "/api/v1/devices/sr:router-1/location", "localhost")
  end

  test "GET returns all seven canonical location fields" do
    conn =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.show(%{"uid" => "sr:router-1"})

    assert %{
             "data" => %{
               "device_uid" => "sr:router-1",
               "location" => %{"type" => "Point", "coordinates" => [-122.4194, 37.7749]},
               "latitude" => 37.7749,
               "longitude" => -122.4194,
               "site_code" => "SFO1",
               "site_name" => "San Francisco POP",
               "location_source" => "manual",
               "location_pinned" => true
             }
           } = json_response(conn, 200)
  end

  test "PATCH accepts equator and prime-meridian coordinates" do
    for {lat, lon} <- [{0.0, 30.0}, {51.5, 0.0}] do
      conn =
        :operator
        |> scoped_conn()
        |> DeviceLocationController.update(%{
          "uid" => "sr:router-1",
          "latitude" => lat,
          "longitude" => lon,
          "site_code" => "EQ1",
          "site_name" => "Axis Site"
        })

      assert %{
               "data" => %{
                 "location" => %{"type" => "Point", "coordinates" => [^lon, ^lat]},
                 "latitude" => ^lat,
                 "longitude" => ^lon,
                 "location_source" => "manual",
                 "location_pinned" => true
               }
             } = json_response(conn, 200)
    end
  end

  test "PATCH rejects Null Island (0, 0), out-of-range, non-string site fields, and invalid location_pinned with 422" do
    conn_null =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.update(%{"uid" => "sr:router-1", "latitude" => 0.0, "longitude" => 0.0})

    assert %{"error" => "null_island", "message" => msg} = json_response(conn_null, 422)
    assert is_binary(msg) and msg != ""

    conn_oob =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.update(%{"uid" => "sr:router-1", "latitude" => 95.0, "longitude" => -122.0})

    assert %{"error" => "latitude_out_of_range"} = json_response(conn_oob, 422)

    conn_bad_site =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.update(%{
        "uid" => "sr:router-1",
        "latitude" => 37.7749,
        "longitude" => -122.4194,
        "site_code" => %{"nested" => "bad"}
      })

    assert %{"error" => "invalid_site_code"} = json_response(conn_bad_site, 422)

    conn_bad_pin =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.update(%{
        "uid" => "sr:router-1",
        "latitude" => 37.7749,
        "longitude" => -122.4194,
        "location_pinned" => "not-a-bool"
      })

    assert %{"error" => "invalid_location_pinned"} = json_response(conn_bad_pin, 422)
  end

  test "DELETE clears coordinates while preserving site identity" do
    conn =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.delete(%{"uid" => "sr:router-1"})

    assert %{
             "data" => %{
               "location" => nil,
               "latitude" => nil,
               "longitude" => nil,
               "site_code" => "SFO1",
               "site_name" => "San Francisco POP",
               "location_source" => nil,
               "location_pinned" => false
             }
           } = json_response(conn, 200)
  end

  test "enforces forbidden and not_found statuses" do
    conn_403 =
      :viewer
      |> scoped_conn()
      |> DeviceLocationController.update(%{"uid" => "sr:router-1", "latitude" => 40.7128, "longitude" => -74.006})

    assert %{"error" => "forbidden"} = json_response(conn_403, 403)

    conn_404 =
      :operator
      |> scoped_conn()
      |> DeviceLocationController.show(%{"uid" => "sr:missing"})

    assert %{"error" => "not_found"} = json_response(conn_404, 404)
  end

  defp scoped_conn(role) do
    scope = Scope.for_user(%{id: Ecto.UUID.generate(), role: role, email: "#{role}@example.net"})
    assign(build_conn(), :current_scope, scope)
  end
end
