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

  describe "extract/1 and pinned?/1" do
    test "returns canonical 7-field view with GeoJSON [longitude, latitude] ordering" do
      device = %{
        metadata: %{
          "latitude" => "37.7749",
          "longitude" => "-122.4194",
          "site_code" => "SITE-A",
          "site_name" => "Synthetic POP A",
          "location_source" => "MANUAL",
          "location_pinned" => " true "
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

    test "returns nil point and coords for invalid or null island metadata and rejects non-true pin strings" do
      for non_true <- ["yes", "1", "false", "", 1] do
        refute DeviceLocation.pinned?(%{"location_pinned" => non_true})
      end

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

  describe "DeviceDiscoveryIngestor metadata normalization" do
    test "sets location_source and accepts equator and prime-meridian coordinates" do
      updates =
        capture_ingested_updates("netbox", [
          %{
            "ip" => "192.0.2.10",
            "hostname" => "eq-router-1.example.net",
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
            "hostname" => "pm-router-1.example.net",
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

    test "recovers equator and prime-meridian coordinates after JSON SDK omitempty drops zero axis without mixing unrelated partials" do
      # Exact wire shape emitted by Go sdk.DeviceLocation (json:",omitempty" drops 0.0)
      # alongside the complete coordinate pair mirrored in metadata.
      wire_json =
        Jason.encode!(%{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "netbox",
          "devices" => [
            %{
              "ip" => "192.0.2.30",
              "hostname" => "eq-wire-1.example.net",
              "location" => %{
                "longitude" => 30.125,
                "site_code" => "EQ-1",
                "site_name" => "Equator Site"
              },
              "metadata" => %{
                "latitude" => 0.0,
                "longitude" => 30.125,
                "location_source" => "netbox"
              }
            },
            %{
              "ip" => "198.51.100.30",
              "hostname" => "pm-wire-1.example.net",
              "location" => %{
                "latitude" => 51.5,
                "site_code" => "PM-1",
                "site_name" => "Prime Meridian Site"
              },
              "metadata" => %{
                "latitude" => 51.5,
                "longitude" => 0.0,
                "location_source" => "netbox"
              }
            },
            %{
              "ip" => "203.0.113.30",
              "hostname" => "partial-mismatch.example.net",
              "location" => %{
                "latitude" => 37.7749,
                "site_code" => "PART-1"
              },
              "metadata" => %{
                "longitude" => -122.4194
              }
            }
          ]
        })

      payload = Jason.decode!(wire_json)
      updates = capture_ingested_payload(payload)

      assert [equator, meridian, mismatched_partial] = updates

      assert equator["metadata"]["latitude"] == 0.0
      assert equator["metadata"]["longitude"] == 30.125
      assert equator["metadata"]["location_source"] == "netbox"
      assert equator["metadata"]["site_code"] == "EQ-1"

      assert meridian["metadata"]["latitude"] == 51.5
      assert meridian["metadata"]["longitude"] == 0.0
      assert meridian["metadata"]["location_source"] == "netbox"
      assert meridian["metadata"]["site_code"] == "PM-1"

      refute Map.has_key?(mismatched_partial["metadata"], "latitude")
      refute Map.has_key?(mismatched_partial["metadata"], "longitude")
      refute Map.has_key?(mismatched_partial["metadata"], "location_source")
    end

    test "rejects null island and out-of-range coordinates and avoids manual source" do
      updates =
        capture_ingested_updates("manual", [
          %{
            "ip" => "192.0.2.20",
            "hostname" => "bad-null.example.net",
            "location" => %{"latitude" => 0.0, "longitude" => 0.0, "site_code" => "BAD-0"}
          },
          %{
            "ip" => "192.0.2.21",
            "hostname" => "bad-oob.example.net",
            "location" => %{"latitude" => 95.0, "longitude" => -122.0}
          },
          %{
            "ip" => "192.0.2.22",
            "hostname" => "spoofed-source.example.net",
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
    capture_ingested_payload(%{
      "schema" => "serviceradar.device_discovery.v1",
      "source" => source,
      "devices" => devices
    })
  end

  defp capture_ingested_payload(payload) do
    parent = self()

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
