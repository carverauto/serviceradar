defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntimeTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Inventory.DeviceLocation
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationComponents
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceSummaryComponents

  @moduletag :db_free

  defmodule FakeLocationService do
    @moduledoc false

    def update(_scope, uid, attrs) do
      send(self(), {:location_update, uid, attrs})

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

    def clear(_scope, uid) do
      send(self(), {:location_clear, uid})

      {:ok,
       %{
         location: nil,
         latitude: nil,
         longitude: nil,
         site_code: "LON1",
         site_name: "London Telehouse North",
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

  test "map pick updates form fields and save updates only the verified displayed device row" do
    other_row = %{"uid" => "sr:router-2", "ip" => "198.51.100.10", "metadata" => %{}}
    socket = base_socket(:operator, %{}, extra_results: [other_row])

    socket =
      socket
      |> DeviceLocationRuntime.open_modal()
      |> DeviceLocationRuntime.handle_map_pick(%{"latitude" => "51.511700", "longitude" => "-0.002100"})

    assert socket.assigns.location_modal_open
    assert socket.assigns.location_target_uid == "sr:router-1"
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

    assert_received {:location_update, "sr:router-1", _attrs}
    refute saved.assigns.location_modal_open
    assert saved.assigns.device_row["latitude"] == 51.5117
    assert saved.assigns.device_row["longitude"] == -0.0021
    assert saved.assigns.device_row["location_source"] == "manual"
    assert saved.assigns.device_row["location_pinned"] == true

    assert saved.assigns.device_row["location"] == %{
             "type" => "Point",
             "coordinates" => [-0.0021, 51.5117]
           }

    # Unrelated rows in results must not be mutated.
    untouched = Enum.find(saved.assigns.results, &(&1["uid"] == "sr:router-2"))
    assert is_nil(untouched["location"])
    assert is_nil(untouched["latitude"])
  end

  test "rejects opening or mutating when displayed query row does not match device_uid" do
    mismatched_row = %{"uid" => "sr:router-other", "ip" => "203.0.113.10", "metadata" => %{}}

    socket =
      DeviceLocationRuntime.assign_defaults(%Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_scope: Scope.for_user(%{id: Ecto.UUID.generate(), role: :operator, email: "op@example.net"}),
          device_uid: "sr:router-1",
          device_row: mismatched_row,
          results: [mismatched_row]
        }
      })

    opened = DeviceLocationRuntime.open_modal(socket)
    refute opened.assigns.location_modal_open
    assert opened.assigns.flash["error"] =~ "does not match"

    saved =
      DeviceLocationRuntime.save(socket, %{
        "latitude" => "40.7128",
        "longitude" => "-74.006",
        "location_pinned" => "true"
      })

    assert saved.assigns.location_error =~ "does not match"
    refute_received {:location_update, _, _}

    cleared = DeviceLocationRuntime.clear(socket)
    assert cleared.assigns.location_error =~ "does not match"
    refute_received {:location_clear, _}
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

  test "clear removes coordinates from device row while keeping site labels" do
    socket =
      :operator
      |> base_socket(%{
        "latitude" => 40.7128,
        "longitude" => -74.006,
        "site_code" => "LON1",
        "site_name" => "London Telehouse North",
        "location_source" => "manual",
        "location_pinned" => true
      })
      |> DeviceLocationRuntime.open_modal()
      |> DeviceLocationRuntime.clear()

    assert_received {:location_clear, "sr:router-1"}
    refute socket.assigns.location_modal_open
    assert is_nil(socket.assigns.device_row["location"])
    assert is_nil(socket.assigns.device_row["latitude"])
    assert socket.assigns.device_row["site_code"] == "LON1"
    assert socket.assigns.device_row["location_pinned"] == false
  end

  test "viewer role cannot open location editor modal" do
    socket = DeviceLocationRuntime.open_modal(base_socket(:viewer))
    refute socket.assigns.location_modal_open
    assert socket.assigns.flash["error"] =~ "permission"
  end

  test "summary section hides location edit button for group-only editors lacking fleet devices.update" do
    row = %{"uid" => "sr:router-1", "hostname" => "leaf-lon1-01.example.net", "ip" => "192.0.2.10", "metadata" => %{}}

    html_group_editor =
      render_component(&DeviceSummaryComponents.device_summary_section/1,
        device_row: row,
        device_deleted: false,
        editing: false,
        can_edit_location: false
      )

    refute html_group_editor =~ ~s(id="device-location-edit-button")

    html_fleet_editor =
      render_component(&DeviceSummaryComponents.device_summary_section/1,
        device_row: row,
        device_deleted: false,
        editing: false,
        can_edit_location: true
      )

    assert html_fleet_editor =~ ~s(id="device-location-edit-button")
  end

  test "modal uses native dialog via ui_modal with MapboxLocationPicker hook and linked inputs" do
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
        has_location: true,
        address_query: "Example Site",
        address_suggestions: [
          %{
            label: "Example Site, Example City, US",
            site_name: "Example Site",
            latitude: 40.7128,
            longitude: -74.006,
            provider: "nominatim"
          }
        ]
      )

    assert html =~ ~s(<dialog)
    assert html =~ ~s(id="device-location-modal")
    assert html =~ ~s(phx-hook="DialogTopLayer")
    assert html =~ ~s(id="device-location-address-search")
    assert html =~ ~s(id="device-location-address-suggestions")
    assert html =~ ~s(role="listbox")
    assert html =~ "Example Site, Example City, US"
    assert html =~ ~s(id="device-location-map-picker")
    assert html =~ ~s(phx-hook="MapboxLocationPicker")
    assert html =~ ~s(data-enabled="false")
    assert html =~ ~s(data-lat-input="device-location-latitude")
    assert html =~ ~s(data-lng-input="device-location-longitude")
    assert html =~ ~s(data-lat="40.712800")
    assert html =~ ~s(data-lng="-74.006000")
  end

  test "address search selection updates coordinates, fills blank site name, and pushes map event" do
    suggestions = [
      %{
        label: "Example Data Center, Springfield, US",
        site_name: "Example Data Center",
        latitude: 39.781721,
        longitude: -89.650148,
        provider: "nominatim"
      }
    ]

    ref = make_ref()

    socket =
      :operator
      |> base_socket()
      |> DeviceLocationRuntime.open_modal()
      |> Map.update!(:assigns, &Map.put(&1, :location_address_request_ref, ref))
      |> DeviceLocationRuntime.finish_address_search(make_ref(), {:ok, {:ok, []}})

    # Stale ref is ignored.
    assert socket.assigns.location_address_request_ref == ref
    refute socket.assigns.location_address_searched

    socket = DeviceLocationRuntime.finish_address_search(socket, ref, {:ok, {:ok, suggestions}})
    assert socket.assigns.location_address_searched
    assert socket.assigns.location_address_suggestions == suggestions

    selected = DeviceLocationRuntime.select_suggestion(socket, "0")
    assert selected.assigns.location_form.params["latitude"] == "39.781721"
    assert selected.assigns.location_form.params["longitude"] == "-89.650148"
    assert selected.assigns.location_form.params["site_name"] == "Example Data Center"
    assert selected.assigns.location_address_query == "Example Data Center, Springfield, US"
    assert selected.assigns.location_address_suggestions == []

    assert [["set_location_picker_point", payload]] =
             selected.private.live_temp.push_events

    assert payload == %{latitude: 39.781721, longitude: -89.650148, zoom: 13}

    # Existing site_name is preserved when picking another suggestion.
    preserved =
      selected
      |> Map.update!(
        :assigns,
        &Map.put(&1, :location_address_suggestions, [
          %{label: "Other", site_name: "Other", latitude: 41.0, longitude: -87.0, provider: "nominatim"}
        ])
      )
      |> DeviceLocationRuntime.select_suggestion("0")

    assert preserved.assigns.location_form.params["site_name"] == "Example Data Center"
  end

  defp base_socket(role, metadata \\ %{}, opts \\ []) do
    scope = Scope.for_user(%{id: Ecto.UUID.generate(), role: role, email: "#{role}@example.net"})
    row = %{"uid" => "sr:router-1", "ip" => "192.0.2.10", "metadata" => metadata}
    extra_results = Keyword.get(opts, :extra_results, [])

    DeviceLocationRuntime.assign_defaults(%Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        current_scope: scope,
        device_uid: "sr:router-1",
        device_row: row,
        results: [row | extra_results]
      }
    })
  end
end
