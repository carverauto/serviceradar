defmodule ServiceRadar.Inventory.DeviceLocationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DeviceDiscoveryIngestor
  alias ServiceRadar.Inventory.DeviceLocation

  describe "validate_coordinates/2" do
    test "accepts valid coordinates including equator and prime meridian" do
      assert {:ok, {0.0, 30.0}} = DeviceLocation.validate_coordinates(0.0, 30.0)
      assert {:ok, {51.5, 0.0}} = DeviceLocation.validate_coordinates(51.5, 0.0)
      assert {:ok, {-90.0, -180.0}} = DeviceLocation.validate_coordinates(-90, -180)
      assert {:ok, {90.0, 180.0}} = DeviceLocation.validate_coordinates(90, 180)

      assert {:ok, {37.7749, -122.4194}} =
               DeviceLocation.validate_coordinates("37.7749", "-122.4194")

      assert {:ok, {0.0, 30.0}} = DeviceLocation.validate_coordinates(" -0.0 ", "30")
    end

    test "rejects null island, out-of-range, non-numeric, and partial coordinates" do
      assert {:error, :null_island} = DeviceLocation.validate_coordinates(0.0, 0.0)
      assert {:error, :null_island} = DeviceLocation.validate_coordinates(0, 0)
      assert {:error, :null_island} = DeviceLocation.validate_coordinates("0", "0.0")
      assert {:error, :null_island} = DeviceLocation.validate_coordinates(-0.0, 0.0)

      assert {:error, :latitude_out_of_range} = DeviceLocation.validate_coordinates(95.0, -122.0)
      assert {:error, :latitude_out_of_range} = DeviceLocation.validate_coordinates(-90.1, 0.0)
      assert {:error, :longitude_out_of_range} = DeviceLocation.validate_coordinates(37.0, 180.1)
      assert {:error, :longitude_out_of_range} = DeviceLocation.validate_coordinates(37.0, -181.0)

      assert {:error, :invalid_coordinates} = DeviceLocation.validate_coordinates("NaN", -122.0)
      assert {:error, :invalid_coordinates} = DeviceLocation.validate_coordinates(:nan, 0.0)
      assert {:error, :invalid_coordinates} = DeviceLocation.validate_coordinates("Infinity", 0.0)

      assert {:error, :invalid_coordinates} =
               DeviceLocation.validate_coordinates("12.3abc", "45.6")

      assert {:error, :invalid_coordinates} = DeviceLocation.validate_coordinates(true, false)

      assert {:error, :partial_coordinates} = DeviceLocation.validate_coordinates(37.7749, nil)
      assert {:error, :partial_coordinates} = DeviceLocation.validate_coordinates(nil, -122.4194)
      assert {:error, :partial_coordinates} = DeviceLocation.validate_coordinates(37.7749, "")
      assert {:error, :missing_coordinates} = DeviceLocation.validate_coordinates(nil, nil)
      assert {:error, :missing_coordinates} = DeviceLocation.validate_coordinates("", " ")
    end
  end

  describe "extract/1" do
    test "returns canonical 7-field view with GeoJSON [longitude, latitude] ordering" do
      device = %{
        metadata: %{
          "latitude" => "37.7749",
          "longitude" => "-122.4194",
          "site_code" => "SITE-A",
          "site_name" => "Synthetic POP A",
          "location_source" => "MANUAL",
          "location_pinned" => "true"
        }
      }

      assert DeviceLocation.extract(device) == %{
               location: %{"type" => "Point", "coordinates" => [-122.4194, 37.7749]},
               latitude: 37.7749,
               longitude: -122.4194,
               site_code: "SITE-A",
               site_name: "Synthetic POP A",
               location_source: "manual",
               location_pinned: true
             }
    end

    test "returns nil point and coords for invalid or null island metadata" do
      metadata = %{
        "latitude" => 0.0,
        "longitude" => 0.0,
        "site_code" => "SITE-B",
        "site_name" => "Synthetic POP B",
        "location_source" => "netbox"
      }

      assert DeviceLocation.extract(metadata) == %{
               location: nil,
               latitude: nil,
               longitude: nil,
               site_code: "SITE-B",
               site_name: "Synthetic POP B",
               location_source: "netbox",
               location_pinned: false
             }
    end
  end

  describe "preserve_pinned_location/2" do
    test "preserves pinned manual coordinates and site metadata over incoming sync data" do
      existing = %{
        "latitude" => 37.7749,
        "longitude" => -122.4194,
        "location_source" => "manual",
        "location_pinned" => true,
        "site_code" => "PIN-1",
        "site_name" => "Pinned POP"
      }

      incoming = %{
        "latitude" => 37.78,
        "longitude" => -122.41,
        "location_source" => "netbox",
        "site_code" => "NB-2",
        "site_name" => "NetBox Site",
        "vendor_name" => "ExampleNet"
      }

      merged = DeviceLocation.preserve_pinned_location(existing, incoming)

      assert merged == %{
               "latitude" => 37.7749,
               "longitude" => -122.4194,
               "location_source" => "manual",
               "location_pinned" => true,
               "site_code" => "PIN-1",
               "site_name" => "Pinned POP",
               "vendor_name" => "ExampleNet"
             }
    end

    test "recognizes string location_pinned and strips incoming site keys absent on pinned row" do
      existing = %{
        "latitude" => 51.5,
        "longitude" => 0.0,
        "location_source" => "manual",
        "location_pinned" => "true"
      }

      incoming = %{
        "latitude" => 52.0,
        "longitude" => 1.0,
        "site_code" => "NB-2",
        "site_name" => "NetBox Site",
        "serial_number" => "SYN-0001"
      }

      merged = DeviceLocation.preserve_pinned_location(existing, incoming)

      assert merged == %{
               "latitude" => 51.5,
               "longitude" => 0.0,
               "location_source" => "manual",
               "location_pinned" => true,
               "serial_number" => "SYN-0001"
             }
    end

    test "strips invalid incoming coordinates and location_pinned when unpinned" do
      existing = %{"latitude" => 37.7749, "longitude" => -122.4194}

      assert DeviceLocation.preserve_pinned_location(existing, %{
               "latitude" => 0.0,
               "longitude" => 0.0,
               "location_source" => "netbox",
               "location_pinned" => true,
               "vendor_name" => "ExampleNet"
             }) == %{"vendor_name" => "ExampleNet"}

      assert DeviceLocation.preserve_pinned_location(existing, %{
               "latitude" => 95.0,
               "longitude" => -122.0,
               "location_source" => "armis",
               "vendor_name" => "ExampleNet"
             }) == %{"vendor_name" => "ExampleNet"}

      assert DeviceLocation.preserve_pinned_location(existing, %{
               "latitude" => 0,
               "longitude" => 30,
               "location_source" => "netbox",
               "location_pinned" => true
             }) == %{
               "latitude" => 0.0,
               "longitude" => 30.0,
               "location_source" => "netbox"
             }
    end
  end

  describe "DeviceDiscoveryIngestor metadata normalization" do
    test "sets location_source and accepts equator and prime-meridian coordinates" do
      updates =
        capture_ingested_updates("netbox", [
          %{
            "ip" => "192.0.2.10",
            "hostname" => "eq-router-1",
            "location" => %{
              "latitude" => 0.0,
              "longitude" => 30.0,
              "site_code" => "EQ-1",
              "site_name" => "Equator Lab"
            },
            "metadata" => %{"location_pinned" => true}
          },
          %{
            "ip" => "198.51.100.10",
            "hostname" => "pm-router-1",
            "location" => %{
              "latitude" => "51.5",
              "longitude" => "0.0",
              "site_code" => "PM-1",
              "site_name" => "Prime Meridian Lab"
            }
          }
        ])

      assert [equator, meridian] = updates

      assert equator["metadata"]["latitude"] == 0.0
      assert equator["metadata"]["longitude"] == 30.0
      assert equator["metadata"]["location_source"] == "netbox"
      assert equator["metadata"]["site_code"] == "EQ-1"
      assert equator["metadata"]["site_name"] == "Equator Lab"
      refute Map.has_key?(equator["metadata"], "location_pinned")

      assert meridian["metadata"]["latitude"] == 51.5
      assert meridian["metadata"]["longitude"] == 0.0
      assert meridian["metadata"]["location_source"] == "netbox"
      assert meridian["metadata"]["site_code"] == "PM-1"
      assert meridian["metadata"]["site_name"] == "Prime Meridian Lab"
      refute Map.has_key?(meridian["metadata"], "location_pinned")
    end

    test "rejects null island and out-of-range coordinates and avoids manual source" do
      updates =
        capture_ingested_updates("manual", [
          %{
            "ip" => "192.0.2.20",
            "location" => %{"latitude" => 0.0, "longitude" => 0.0, "site_code" => "BAD-0"}
          },
          %{
            "ip" => "192.0.2.21",
            "location" => %{"latitude" => 95.0, "longitude" => -122.0}
          },
          %{
            "ip" => "192.0.2.22",
            "location" => %{"latitude" => 40.7128, "longitude" => -74.006},
            "metadata" => %{"location_pinned" => true}
          }
        ])

      assert [null_island, out_of_range, spoofed_source] = updates

      refute Map.has_key?(null_island["metadata"], "latitude")
      refute Map.has_key?(null_island["metadata"], "longitude")
      refute Map.has_key?(null_island["metadata"], "location_source")
      assert null_island["metadata"]["site_code"] == "BAD-0"

      refute Map.has_key?(out_of_range["metadata"], "latitude")
      refute Map.has_key?(out_of_range["metadata"], "longitude")
      refute Map.has_key?(out_of_range["metadata"], "location_source")

      assert spoofed_source["metadata"]["latitude"] == 40.7128
      assert spoofed_source["metadata"]["longitude"] == -74.006
      assert spoofed_source["metadata"]["location_source"] == "plugin"
      refute Map.has_key?(spoofed_source["metadata"], "location_pinned")
    end
  end

  defp capture_ingested_updates(source, devices) do
    parent = self()

    payload = %{
      "schema" => "serviceradar.device_discovery.v1",
      "source" => source,
      "devices" => devices
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{"partition" => "default"},
               membership_preflight: fn _payload, _ctx -> :ok end,
               membership_sync: fn _payload, _ctx -> :ok end,
               source_observation_preflight: fn _env, _updates, _ctx -> {:ok, :process} end,
               source_observation_sync: fn _env, _updates, _ctx -> :ok end,
               device_sync: fn updates, _ctx ->
                 send(parent, {:captured_updates, updates})
                 :ok
               end
             )

    assert_receive {:captured_updates, updates}
    updates
  end
end
