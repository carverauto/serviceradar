defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntimeTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationComponents
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntime

  @moduletag :db_free

  defmodule FakeLocationService do
    @moduledoc false

    def update(_scope, _uid, attrs) do
      with {:ok, {lat, lon}} <-
             DeviceLocation.validate_coordinates(Map.get(attrs, "latitude"), Map.get(attrs, "longitude")) do
        {:ok,
         %{
           location: %{"type" => "Point", "coordinates" => [lon, lat]},
           latitude: lat,
           longitude: lon,
           site_code: blank_to_nil(Map.get(attrs, "site_code")),
           site_name: blank_to_nil(Map.get(attrs, "site_name")),
           location_source: "manual",
           location_pinned: Map.get(attrs, "location_pinned", true) == true
         }}
      end
    end

    def clear(_scope, _uid) do
      {:ok,
       %{
         location: nil,
         latitude: nil,
         longitude: nil,
         site_code: nil,
         site_name: nil,
         location_source: nil,
         location_pinned: false
       }}
    end

    defp blank_to_nil(v) when is_binary(v) do
      case String.trim(v) do
        "" -> nil
        trimmed -> trimmed
      end
    end

    defp blank_to_nil(v), do: v
  end

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :device_location_service)
    Application.put_env(:serviceradar_web_ng, :device_location_service, FakeLocationService)

    on_exit(fn ->
      if is_nil(previous) do
        Application.delete_env(:serviceradar_web_ng, :device_location_service)
      else
        Application.put_env(:serviceradar_web_ng, :device_location_service, previous)
      end
    end)

    :ok
  end

  test "map pick updates form fields and save updates device row with pinned manual location" do
    socket = base_socket(:operator)

    socket =
      socket
      |> DeviceLocationRuntime.open_modal()
      |> DeviceLocationRuntime.handle_map_pick(%{"latitude" => "51.511700", "longitude" => "-0.002100"})

    assert socket.assigns.location_modal_open
    assert socket.assigns.location_form.params["latitude"] == "51.511700"
    assert socket.assigns.location_form.params["longitude"] == "-0.002100"

    saved =
      DeviceLocationRuntime.save(socket, %{
        "latitude" => "51.511700",
        "longitude" => "-0.002100",
        "site_name" => "London Telehouse North",
        "site_code" => "LON1",
        "location_pinned" => "true"
      })

    refute saved.assigns.location_modal_open
    assert saved.assigns.device_row["latitude"] == 51.5117
    assert saved.assigns.device_row["longitude"] == -0.0021
    assert saved.assigns.device_row["location_source"] == "manual"
    assert saved.assigns.device_row["location_pinned"] == true

    assert saved.assigns.device_row["location"] == %{
             "type" => "Point",
             "coordinates" => [-0.0021, 51.5117]
           }
  end

  test "manual entry validation rejects Null Island inline without closing modal" do
    socket =
      :operator
      |> base_socket()
      |> DeviceLocationRuntime.open_modal()
      |> DeviceLocationRuntime.handle_form_change(%{"latitude" => "0", "longitude" => "0"})
      |> DeviceLocationRuntime.save(%{"latitude" => "0", "longitude" => "0", "location_pinned" => "true"})

    assert socket.assigns.location_modal_open
    assert is_binary(socket.assigns.location_error)
    assert socket.assigns.location_error =~ "(0, 0)"
  end

  test "clear removes coordinates from device row" do
    socket =
      :operator
      |> base_socket(%{
        "latitude" => 40.7128,
        "longitude" => -74.006,
        "location_source" => "manual",
        "location_pinned" => true
      })
      |> DeviceLocationRuntime.open_modal()
      |> DeviceLocationRuntime.clear()

    refute socket.assigns.location_modal_open
    assert is_nil(socket.assigns.device_row["location"])
    assert is_nil(socket.assigns.device_row["latitude"])
    assert socket.assigns.device_row["location_pinned"] == false
  end

  test "viewer role cannot open location editor modal" do
    socket = DeviceLocationRuntime.open_modal(base_socket(:viewer))
    refute socket.assigns.location_modal_open
    assert socket.assigns.flash["error"] =~ "permission"
  end

  test "modal renders MapboxLocationPicker hook with linked manual inputs even when Mapbox disabled" do
    socket =
      :operator
      |> base_socket()
      |> DeviceLocationRuntime.open_modal()
      |> DeviceLocationRuntime.handle_map_pick(%{"latitude" => "40.712800", "longitude" => "-74.006000"})

    html =
      render_component(&DeviceLocationComponents.device_location_modal/1,
        open: true,
        form: socket.assigns.location_form,
        error: nil,
        mapbox: %{enabled: false, access_token: ""},
        device_display_name: "leaf-lon1-01.example.net",
        has_location: true
      )

    assert html =~ ~s(id="device-location-map-picker")
    assert html =~ ~s(phx-hook="MapboxLocationPicker")
    assert html =~ ~s(data-enabled="false")
    assert html =~ ~s(data-lat-input="device-location-latitude")
    assert html =~ ~s(data-lng-input="device-location-longitude")
    assert html =~ ~s(data-lat="40.712800")
    assert html =~ ~s(data-lng="-74.006000")
  end

  defp base_socket(role, metadata \\ %{}) do
    scope = Scope.for_user(%{id: Ecto.UUID.generate(), role: role, email: "#{role}@example.net"})
    row = %{"uid" => "sr:router-1", "ip" => "192.0.2.10", "metadata" => metadata}

    DeviceLocationRuntime.assign_defaults(%Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: scope,
        device_uid: "sr:router-1",
        device_row: row,
        results: [row]
      }
    })
  end
end
