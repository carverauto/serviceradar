defmodule ServiceRadar.Inventory.DeviceDiscoveryIngestorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DeviceDiscoveryIngestor
  alias ServiceRadar.Inventory.DeviceSourceObservationIngestor

  test "translates plugin device discovery envelopes into inventory updates" do
    parent = self()

    payload = %{
      "status" => "OK",
      "summary" => "discovered wireless inventory",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "wifi-network-map",
          "collection_id" => "csv-seed-2026-05-01",
          "reference_hash" => "ref-sha",
          "devices" => [
            %{
              "hostname" => "SITE01-MDF001-WAP001",
              "ip" => "192.0.2.249",
              "mac" => "00:00:5e:00:53:01",
              "serial" => "SN0000000001",
              "vendor_name" => "Aruba",
              "model" => "325",
              "type" => "access_point",
              "role" => "ap_bridge",
              "status" => "Up",
              "is_available" => true,
              "location" => %{
                "site_code" => "ZZA",
                "site_name" => "Example Regional Airport",
                "latitude" => 10.0000,
                "longitude" => -20.0000
              }
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
               actor: :actor,
               device_sync: fn updates, context ->
                 send(parent, {:device_sync, updates, context})
                 :ok
               end
             )

    assert_receive {:device_sync, [update], %{actor: :actor}}
    assert update["source"] == "wifi-network-map"
    assert update["partition"] == "local"
    assert update["hostname"] == "SITE01-MDF001-WAP001"
    assert update["metadata"]["integration_type"] == "wifi-network-map"
    assert update["metadata"]["integration_id"] == "wifi-network-map:access_point:SN0000000001"
    assert update["metadata"]["device_type"] == "access_point"
    assert update["metadata"]["device_role"] == "ap_bridge"
    assert update["metadata"]["site_code"] == "ZZA"
    assert update["metadata"]["latitude"] == 10.0000
  end

  test "a source-less envelope under a non-AWX payload keeps plugin-prefixed identity" do
    parent = self()

    payload = %{
      "status" => "OK",
      "source" => "synthetic-inventory",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "devices" => [
            %{"hostname" => "host03.example.com", "serial" => "SN0000000003", "type" => "switch"}
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
               actor: :actor,
               device_sync: fn updates, _context ->
                 send(parent, {:device_sync, updates})
                 :ok
               end
             )

    assert_receive {:device_sync, [update]}
    assert update["metadata"]["integration_type"] == "plugin"
    assert update["metadata"]["integration_id"] == "plugin:switch:SN0000000003"
  end

  test "lifts OpenText Network Automation os, hardware, owner, and managed flags onto the inventory update" do
    parent = self()

    payload = %{
      "status" => "OK",
      "summary" => "OpenText Network Automation inventory collected: 1 devices",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "opentext-nom",
          "collection_id" => "col-1",
          "devices" => [
            %{
              "device_id" => "71061",
              "hostname" => "SITE02-MDF001-CSW001",
              "ip" => "10.7.84.1",
              "serial" => "VN4BM3P0W5",
              "vendor_name" => "Aruba",
              "model" => "JL659A 6300M",
              "type" => "Switch",
              "status" => "Managed",
              "is_available" => true,
              "location" => %{"site_name" => "Example Production"},
              "labels" => %{
                "discovery_source" => "opentext-nom",
                "inventory_source" => "opentext-nom"
              },
              "metadata" => %{
                "integration_id" => "opentext-nom:v1:network-automation-prod:device:71061",
                "integration_type" => "opentext-nom",
                "is_managed" => true,
                "os" => %{"name" => "ArubaOS-CX", "version" => "FL.10.13.1161"},
                "hw_info" => %{
                  "serial_number" => "VN4BM3P0W5",
                  "chassis_serials" => ["VN4BM3P0W5", "VN4BM3P0X3"],
                  "memory_bytes" => 7_973_057_331,
                  "total_ports" => 120
                },
                "owner" => %{"name" => "Example NOC"},
                "source_metadata" => %{"geographical_location" => "TPECS_MDF1"}
              }
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
               actor: :actor,
               device_sync: fn updates, context ->
                 send(parent, {:device_sync, updates, context})
                 :ok
               end
             )

    assert_receive {:device_sync, [update], %{actor: :actor}}
    assert update["is_managed"] == true
    assert update["os"]["name"] == "ArubaOS-CX"
    assert update["os"]["version"] == "FL.10.13.1161"
    assert update["hw_info"]["serial_number"] == "VN4BM3P0W5"
    assert update["hw_info"]["chassis_serials"] == ["VN4BM3P0W5", "VN4BM3P0X3"]
    assert update["hw_info"]["memory_bytes"] == 7_973_057_331
    assert update["owner"]["name"] == "Example NOC"
    assert update["tags"]["inventory_source"] == "opentext-nom"
    assert update["metadata"]["os_name"] == "ArubaOS-CX"
    assert update["metadata"]["geographical_location"] == "TPECS_MDF1"
  end

  test "forwards plugin facts without dropping source metadata" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "opentext-nom",
          "metadata" => %{"source_instance" => "network-automation-prod"},
          "devices" => [
            %{
              "hostname" => "kiosk-1",
              "ip" => "10.100.159.26",
              "mac" => "00:00:5E:00:53:7B",
              "metadata" => %{
                "facts" => %{
                  "switch_port_attachment" => %{
                    "switch_hostname" => "SWITCH03.EXAMPLE.COM",
                    "port" => "1/1/7"
                  }
                },
                "opentext_nom_access_switch" => "SWITCH03.EXAMPLE.COM:1/1/7"
              }
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
               actor: :actor,
               device_sync: fn updates, context ->
                 send(parent, {:device_sync, updates, context})
                 :ok
               end
             )

    assert_receive {:device_sync, [update], %{actor: :actor}}
    assert update["facts"]["switch_port_attachment"]["port"] == "1/1/7"
    assert update["source_instance"] == "network-automation-prod"
    assert update["metadata"]["opentext_nom_access_switch"] == "SWITCH03.EXAMPLE.COM:1/1/7"
  end

  test "preserves unmanaged HPNA devices as is_managed false" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "opentext-nom",
          "devices" => [
            %{
              "hostname" => "inactive-sw",
              "ip" => "10.0.0.2",
              "status" => "Unmanaged",
              "metadata" => %{"is_managed" => false, "integration_id" => "na:device:2"}
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{},
               actor: :actor,
               device_sync: fn updates, _context ->
                 send(parent, {:device_sync, updates})
                 :ok
               end
             )

    assert_receive {:device_sync, [update]}
    assert update["is_managed"] == false
  end

  describe "integration_id minting" do
    alias ServiceRadar.Inventory.Identity.Ids
    alias ServiceRadar.Inventory.Sync.Normalize
    alias ServiceRadar.Inventory.Sync.SourcePolicy

    defp ingest_device(device) do
      parent = self()

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "test-source",
            "devices" => [device]
          }
        ]
      }

      assert :ok =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
                 actor: :actor,
                 device_sync: fn updates, context ->
                   send(parent, {:device_sync, updates, context})
                   :ok
                 end
               )

      assert_receive {:device_sync, [update], %{actor: :actor}}
      update
    end

    test "prefers plugin-supplied integration_id over serial, hardware id, and MAC" do
      update =
        ingest_device(%{
          "type" => "camera",
          "serial" => "SER123",
          "uuid" => "9c3f9f2a-0000-4000-8000-000000000001",
          "hostname" => "cam-01.example.com",
          "mac" => "00:00:5e:00:53:01",
          "ip" => "192.0.2.5",
          "metadata" => %{"integration_id" => "test-source:v2:lab:camera:explicit-1"}
        })

      assert update["metadata"]["integration_id"] == "test-source:v2:lab:camera:explicit-1"
    end

    test "prefers serial over every other key" do
      update =
        ingest_device(%{
          "type" => "camera",
          "serial" => "SER123",
          "uuid" => "9c3f9f2a-0000-4000-8000-000000000001",
          "hostname" => "cam-01",
          "mac" => "00:00:5e:00:53:01",
          "ip" => "10.0.0.5"
        })

      assert update["metadata"]["integration_id"] == "test-source:camera:SER123"
    end

    test "prefers stable hardware id over hostname and MAC when serial is absent" do
      update =
        ingest_device(%{
          "type" => "camera",
          "uuid" => "9c3f9f2a-0000-4000-8000-000000000001",
          "hostname" => "cam-01",
          "mac" => "00:00:5e:00:53:01",
          "ip" => "10.0.0.5"
        })

      assert update["metadata"]["integration_id"] ==
               "test-source:camera:9c3f9f2a-0000-4000-8000-000000000001"
    end

    # Accepted trade-off: without a plugin-supplied stable id, a rotating MAC
    # changes the derived integration_id and may create a visible duplicate;
    # that is preferred over merging distinct same-named devices.
    test "does not key on the hostname; falls back to the MAC" do
      update =
        ingest_device(%{
          "type" => "camera",
          "hostname" => "cam-01.example.com",
          "mac" => "00:00:5e:00:53:11",
          "ip" => "192.0.2.11"
        })

      assert update["metadata"]["integration_id"] == "test-source:camera:00005E005311"

      rotated =
        ingest_device(%{
          "type" => "camera",
          "hostname" => "cam-01.example.com",
          "mac" => "00:00:5e:00:53:12",
          "ip" => "192.0.2.11"
        })

      assert rotated["metadata"]["integration_id"] == "test-source:camera:00005E005312"
      refute rotated["metadata"]["integration_id"] == update["metadata"]["integration_id"]
    end

    test "uses the first valid normalized MAC when MAC is the only key" do
      update = ingest_device(%{"type" => "camera", "mac" => "00:00:5e:00:53:01"})

      assert update["metadata"]["integration_id"] == "test-source:camera:00005E005301"

      # Format variations and multi-value blobs cannot rotate the id.
      for mac <- ["00-00-5E-00-53-01", "0000.5e00.5301", "00:00:5e:00:53:01,de:ad:be:ef:00:01"] do
        variant = ingest_device(%{"type" => "camera", "mac" => mac})

        assert variant["metadata"]["integration_id"] == update["metadata"]["integration_id"],
               "MAC variant #{inspect(mac)} rotated the integration_id"
      end
    end

    test "mints no integration_id from an invalid MAC" do
      update = ingest_device(%{"type" => "camera", "mac" => "not-a-mac", "ip" => "10.0.0.9"})

      refute Map.has_key?(update["metadata"], "integration_id")
    end

    test "derives no integration_id when only hostname and address are present" do
      update =
        ingest_device(%{
          "type" => "host",
          "hostname" => "host03.example.com",
          "ip" => "198.51.100.30"
        })

      refute Map.has_key?(update["metadata"], "integration_id")
      assert update["ip"] == "198.51.100.30"
    end

    test "skips a hostname-only record and counts no_identity_evidence" do
      parent = self()

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "test-source",
            "devices" => [
              %{"type" => "host", "hostname" => "host04.example.com"}
            ]
          }
        ]
      }

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 1}} =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
                 actor: :actor,
                 device_sync: fn updates, context ->
                   send(parent, {:device_sync, updates, context})
                   :ok
                 end
               )

      refute_received {:device_sync, _, _}
    end

    test "syncs valid records and counts skipped no_identity_evidence records in a mixed batch" do
      parent = self()

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "test-source",
            "devices" => [
              %{"type" => "host", "hostname" => "host05.example.com"},
              %{"type" => "host", "mac" => "not-a-mac"},
              %{
                "type" => "host",
                "hostname" => "host06.example.com",
                "ip" => "198.51.100.36"
              }
            ]
          }
        ]
      }

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 2}} =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
                 actor: :actor,
                 device_sync: fn updates, context ->
                   send(parent, {:device_sync, updates, context})
                   :ok
                 end
               )

      assert_receive {:device_sync, [update], %{actor: :actor}}
      assert update["ip"] == "198.51.100.36"
      refute Map.has_key?(update["metadata"], "integration_id")
    end

    test "derives no integration_id from a locally administered or multicast MAC, and still writes a locally administered MAC without an address" do
      local_only =
        ingest_device(%{
          "type" => "host",
          "hostname" => "host10.example.com",
          "mac" => "02:00:5e:00:53:a1"
        })

      assert local_only["mac"] == "02:00:5e:00:53:a1"
      refute Map.has_key?(local_only["metadata"], "integration_id")

      multicast =
        ingest_device(%{
          "type" => "host",
          "mac" => "01:00:5e:00:53:01",
          "ip" => "192.0.2.15"
        })

      refute Map.has_key?(multicast["metadata"], "integration_id")

      mixed =
        ingest_device(%{
          "type" => "host",
          "mac" => "02:00:5e:00:53:a1,00:00:5e:00:53:a2"
        })

      assert mixed["metadata"]["integration_id"] == "test-source:host:00005E0053A2"
    end

    test "writes a record whose only evidence is a valid locally administered MAC after an invalid metadata entry" do
      update =
        ingest_device(%{
          "type" => "host",
          "metadata" => %{"mac_addresses" => ["not-a-mac", "02:00:5e:00:53:b1"]}
        })

      assert update["mac"] == "02005E0053B1"
      refute Map.has_key?(update["metadata"], "integration_id")
    end

    test "derives integration_id from a universal metadata MAC after a locally administered one" do
      update =
        ingest_device(%{
          "type" => "host",
          "metadata" => %{"mac_addresses" => ["02:00:5e:00:53:c1", "00:00:5e:00:53:c2"]}
        })

      assert update["metadata"]["integration_id"] == "test-source:host:00005E0053C2"
    end

    test "prefers a universal primary MAC over metadata MACs for the derived integration_id" do
      update =
        ingest_device(%{
          "type" => "host",
          "mac" => "00:00:5e:00:53:d1",
          "metadata" => %{"mac_addresses" => ["00:00:5e:00:53:d2"]}
        })

      assert update["metadata"]["integration_id"] == "test-source:host:00005E0053D1"
    end

    test "writes a record whose only evidence is a locally administered alt_mac metadata key" do
      update =
        ingest_device(%{
          "type" => "host",
          "metadata" => %{"alt_mac:02:00:5e:00:53:e1" => true}
        })

      assert update["mac"] == "02005E0053E1"
      refute Map.has_key?(update["metadata"], "integration_id")
    end

    test "derives integration_id from a universal alt_mac metadata key" do
      update =
        ingest_device(%{
          "type" => "host",
          "metadata" => %{"alt_mac:00:00:5e:00:53:e2" => true}
        })

      assert update["metadata"]["integration_id"] == "test-source:host:00005E0053E2"
    end

    test "skips addressless records whose only ids the resolver cannot use" do
      parent = self()

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "test-source",
            "devices" => [
              %{"device_id" => "test-source:host:7", "hostname" => "host07.example.com"},
              %{"type" => "host", "metadata" => %{"integration_id" => "12345"}}
            ]
          }
        ]
      }

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 2}} =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
                 actor: :actor,
                 device_sync: fn updates, context ->
                   send(parent, {:device_sync, updates, context})
                   :ok
                 end
               )

      refute_received {:device_sync, _, _}
    end

    test "repeated addressless sightings by a locally administered MAC resolve to one device id" do
      device = %{"type" => "host", "mac" => "02:00:5e:00:53:f1"}

      resolve = fn update ->
        update
        |> Normalize.normalize_update()
        |> SourcePolicy.effective_identifiers()
        |> Ids.generate_deterministic_device_id()
      end

      first = resolve.(ingest_device(device))
      second = resolve.(ingest_device(device))

      assert first == second
    end

    test "skips an addressless record whose only id is an observer agent's id" do
      parent = self()

      device = %{"type" => "host", "metadata" => %{"agent_id" => "agent-observer-01"}}

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "network_discovery",
            "devices" => [device]
          }
        ]
      }

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 1}} =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
                 actor: :actor,
                 device_sync: fn updates, context ->
                   send(parent, {:device_sync, updates, context})
                   :ok
                 end
               )

      refute_received {:device_sync, _, _}

      ids =
        %{"source" => "network_discovery", "metadata" => device["metadata"]}
        |> Normalize.normalize_update()
        |> SourcePolicy.effective_identifiers()

      refute Ids.has_strong_identifier?(ids)
    end

    test "derives integration_id from the MAC when the plugin sends a blank integration_id" do
      update =
        ingest_device(%{
          "type" => "host",
          "mac" => "00:00:5e:00:53:41",
          "metadata" => %{"integration_id" => ""}
        })

      assert update["metadata"]["integration_id"] == "test-source:host:00005E005341"
    end

    test "skips a record whose only address is not an IP" do
      parent = self()

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "test-source",
            "devices" => [
              %{"type" => "host", "hostname" => "host12.example.com", "ip" => "unknown"}
            ]
          }
        ]
      }

      assert {:settled, :no_identity_evidence, %{no_identity_evidence: 1}} =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "local"},
                 actor: :actor,
                 device_sync: fn updates, context ->
                   send(parent, {:device_sync, updates, context})
                   :ok
                 end
               )

      refute_received {:device_sync, _, _}
    end
  end

  test "ignores plugin results without device discovery envelopes" do
    parent = self()

    assert :ok =
             DeviceDiscoveryIngestor.ingest(%{"status" => "OK"}, %{},
               actor: :actor,
               device_sync: fn updates, context ->
                 send(parent, {:unexpected_device_sync, updates, context})
                 :ok
               end
             )

    refute_received {:unexpected_device_sync, _, _}
  end

  test "routes a complete plugin inventory collection through device sync before source activation" do
    parent = self()

    payload = %{
      "status" => "OK",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "example-inventory",
          "collection_id" => "example-collection-1",
          "reference_hash" => String.duplicate("a", 64),
          "observed_at" => "2026-07-13T18:00:00Z",
          "metadata" => %{
            "source_instance" => "example-prod",
            "snapshot_complete" => true,
            "query_hash" => String.duplicate("b", 64)
          },
          "devices" => [
            %{
              "device_id" => "201",
              "hostname" => "site02-sw-01",
              "ip" => "192.0.2.20",
              "serial" => "FOC1234ABC",
              "vendor_name" => "Cisco",
              "metadata" => %{
                "integration_id" => "example-inventory:v1:example-prod:device:201",
                "integration_type" => "example-inventory",
                "source_metadata" => %{
                  "instance_id" => "example-prod",
                  "partition" => "IAD"
                }
              }
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
               actor: :actor,
               device_sync: fn updates, _context ->
                 send(parent, {:device_sync, updates})
                 :ok
               end,
               source_observation_preflight: fn envelope, updates, context ->
                 send(parent, {:source_preflight, envelope, updates, context})
                 {:ok, :process}
               end,
               source_observation_sync: fn envelope, updates, context ->
                 send(parent, {:source_sync, envelope, updates, context})
                 :ok
               end
             )

    assert_receive {:source_preflight, preflight_envelope, [preflight_update], preflight_context}
    assert preflight_envelope["collection_id"] == "example-collection-1"
    assert preflight_update["source"] == "example-inventory"
    assert preflight_context == %{actor: :actor, partition: "default"}

    assert_receive {:device_sync, [update]}
    assert update["source"] == "example-inventory"
    assert update["metadata"]["integration_type"] == "example-inventory"
    assert update["metadata"]["serial_number"] == "FOC1234ABC"

    assert_receive {:source_sync, envelope, [^update], context}
    assert envelope["collection_id"] == "example-collection-1"
    assert context == %{actor: :actor, partition: "default"}
  end

  defp complete_collection(devices) do
    %{
      "status" => "OK",
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "example-inventory",
          "collection_id" => "example-collection-2",
          "reference_hash" => String.duplicate("c", 64),
          "observed_at" => "2026-07-13T18:00:00Z",
          "metadata" => %{
            "source_instance" => "example-prod",
            "snapshot_complete" => true,
            "query_hash" => String.duplicate("d", 64)
          },
          "devices" => devices
        }
      ]
    }
  end

  defp ingest_complete_collection(payload, check_result) do
    parent = self()

    DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
      actor: :actor,
      device_sync: fn updates, _context ->
        send(parent, {:device_sync, updates})
        :ok
      end,
      source_observation_preflight: fn envelope, updates, context ->
        DeviceSourceObservationIngestor.preflight(envelope, updates, context,
          allow_missing_integration_id: true,
          checker: fn _snapshot ->
            send(parent, :snapshot_checked)
            check_result
          end
        )
      end,
      source_observation_sync: fn envelope, updates, context ->
        DeviceSourceObservationIngestor.ingest(envelope, updates, context,
          resolver: fn _devices, _partition -> {:ok, %{}} end,
          activator: fn _snapshot, _observations ->
            send(parent, :snapshot_activated)
            :ok
          end
        )
      end
    )
  end

  @hostname_only_record %{
    "device_id" => "example-inventory:device:301",
    "hostname" => "host08.example.com"
  }

  @identified_record %{
    "device_id" => "example-inventory:device:302",
    "ip" => "192.0.2.32",
    "metadata" => %{
      "integration_id" => "example-inventory:v1:example-prod:device:302",
      "integration_type" => "example-inventory"
    }
  }

  test "a complete collection with a skipped no_identity_evidence record is checked but not activated" do
    payload = complete_collection([@hostname_only_record, @identified_record])

    assert {:settled, :no_identity_evidence, %{no_identity_evidence: 1}} =
             ingest_complete_collection(payload, {:ok, :process})

    assert_received :snapshot_checked
    assert_received {:device_sync, [update]}
    assert update["ip"] == "192.0.2.32"
    refute_received :snapshot_activated
  end

  test "a stale complete collection with a skipped record is rejected before canonical sync" do
    payload = complete_collection([@hostname_only_record, @identified_record])

    assert {:settled, :stale_source_snapshot, _meta} =
             ingest_complete_collection(payload, {:error, :stale_source_snapshot})

    assert_received :snapshot_checked
    refute_received {:device_sync, _}
    refute_received :snapshot_activated
  end

  test "a complete collection writes records admitted without a source integration id but is not activated" do
    payload =
      complete_collection([
        %{
          "device_id" => "example-inventory:device:303",
          "hostname" => "host09.example.com",
          "mac" => "02:00:5e:00:53:33"
        },
        %{
          "device_id" => "example-inventory:device:304",
          "hostname" => "host10.example.com",
          "ip" => "192.0.2.34"
        },
        @identified_record
      ])

    assert :ok = ingest_complete_collection(payload, {:ok, :process})

    assert_received :snapshot_checked
    assert_received {:device_sync, updates}

    assert Enum.map(updates, & &1["device_id"]) == [
             "example-inventory:device:303",
             "example-inventory:device:304",
             "example-inventory:device:302"
           ]

    refute_received :snapshot_activated
  end

  test "a complete collection with a foreign explicit integration id is still refused" do
    payload =
      complete_collection([
        %{
          "device_id" => "example-inventory:device:305",
          "ip" => "192.0.2.35",
          "metadata" => %{"integration_id" => "other-source:device:305"}
        },
        @identified_record
      ])

    assert {:refused, :invalid_source_integration_id, _meta} =
             ingest_complete_collection(payload, {:ok, :process})

    refute_received :snapshot_checked
    refute_received {:device_sync, _}
    refute_received :snapshot_activated
  end

  test "a complete collection with a non-string integration id is refused under every spelling" do
    for {field, malformed} <- [
          {%{"metadata" => %{"integration_id" => true}}, "metadata.integration_id"},
          {%{"metadata" => %{"integrationId" => %{"id" => 306}}}, "metadata.integrationId"},
          {%{"integration_id" => false}, "integration_id"},
          {%{"integrationId" => ["example-inventory:device:306"]}, "integrationId"}
        ] do
      record =
        Map.merge(
          %{"device_id" => "example-inventory:device:306", "ip" => "192.0.2.36"},
          field
        )

      payload = complete_collection([record, @identified_record])

      assert {:refused, :invalid_source_integration_id, _meta} =
               ingest_complete_collection(payload, {:ok, :process}),
             "malformed #{malformed} was not refused"

      refute_received :snapshot_checked
      refute_received {:device_sync, _}
      refute_received :snapshot_activated
    end
  end

  test "a complete collection reusing a source object id for an id-less record is refused" do
    payload =
      complete_collection([
        @identified_record,
        %{
          "device_id" => @identified_record["device_id"],
          "hostname" => "host11.example.com",
          "mac" => "02:00:5e:00:53:36"
        }
      ])

    assert {:refused, :duplicate_source_object, _meta} =
             ingest_complete_collection(payload, {:ok, :process})

    refute_received :snapshot_checked
    refute_received {:device_sync, _}
    refute_received :snapshot_activated
  end

  test "rejects stale plugin inventory collections before canonical device sync" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "example-inventory",
          "devices" => [
            %{
              "device_id" => "example-inventory:v1:lab:device:1",
              "hostname" => "site02-sw-01",
              "metadata" => %{"integration_id" => "example-inventory:v1:lab:device:1"}
            }
          ]
        }
      ]
    }

    assert {:settled, :stale_source_snapshot,
            %{partition: "default", agent_id: nil, assignment_id: nil}} =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
               actor: :actor,
               source_observation_preflight: fn _envelope, _updates, _context ->
                 {:error, :stale_source_snapshot}
               end,
               device_sync: fn _updates, _context ->
                 send(parent, :unexpected_device_sync)
                 :ok
               end,
               source_observation_sync: fn _envelope, _updates, _context ->
                 send(parent, :unexpected_source_sync)
                 :ok
               end
             )

    refute_received :unexpected_device_sync
    refute_received :unexpected_source_sync
  end

  test "idempotent plugin inventory collections skip canonical and source writes" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "example-inventory",
          "devices" => [
            %{
              "device_id" => "example-inventory:v1:lab:device:1",
              "hostname" => "site02-sw-01",
              "metadata" => %{"integration_id" => "example-inventory:v1:lab:device:1"}
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
               actor: :actor,
               source_observation_preflight: fn _envelope, _updates, _context ->
                 {:ok, :idempotent}
               end,
               device_sync: fn _updates, _context ->
                 send(parent, :unexpected_device_sync)
                 :ok
               end,
               source_observation_sync: fn _envelope, _updates, _context ->
                 send(parent, :unexpected_source_sync)
                 :ok
               end
             )

    refute_received :unexpected_device_sync
    refute_received :unexpected_source_sync
  end

  test "advertises support only for device discovery payloads" do
    discovery = %{
      "device_discovery" => [
        %{"schema" => "serviceradar.device_discovery.v1", "devices" => []}
      ]
    }

    assert DeviceDiscoveryIngestor.supports?(discovery, %{})
    assert DeviceDiscoveryIngestor.supports?([%{"summary" => "ignored"}, discovery], %{})
    refute DeviceDiscoveryIngestor.supports?(%{"events" => [%{"kind" => "camera"}]}, %{})
    refute DeviceDiscoveryIngestor.supports?("not a payload", %{})
  end

  test "reconciles AWX memberships only after device sync succeeds" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => [
            %{
              "device_id" => "awx:controller:host:100",
              "hostname" => "node-1",
              "metadata" => %{"integration_id" => "awx:v2:controller:host:100"}
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{},
               actor: :actor,
               device_sync: fn _updates, _context ->
                 send(parent, :device_sync_finished)
                 :ok
               end,
               membership_sync: fn ^payload, %{actor: :actor} ->
                 send(parent, :membership_sync_started)
                 :ok
               end
             )

    assert_receive :device_sync_finished
    assert_receive :membership_sync_started
  end

  test "reconciles source observations before AWX memberships" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "collection_id" => "awx-collection-1",
          "devices" => [
            %{
              "device_id" => "awx:controller:host:100",
              "hostname" => "node-1",
              "metadata" => %{"integration_id" => "awx:v2:controller:host:100"}
            }
          ]
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
               actor: :actor,
               source_observation_preflight: fn _envelope, _updates, _context ->
                 send(parent, {:phase, :source_preflight})
                 {:ok, :process}
               end,
               device_sync: fn _updates, _context ->
                 send(parent, {:phase, :device_sync})
                 :ok
               end,
               source_observation_sync: fn _envelope, _updates, _context ->
                 send(parent, {:phase, :source_sync})
                 :ok
               end,
               membership_sync: fn ^payload, %{actor: :actor} ->
                 send(parent, {:phase, :membership_sync})
                 :ok
               end
             )

    phases =
      for _ <- 1..4 do
        assert_receive {:phase, phase}
        phase
      end

    assert phases == [:source_preflight, :device_sync, :source_sync, :membership_sync]
  end

  test "does not reconcile memberships when device sync fails" do
    parent = self()
    payload = awx_payload_with_device()

    assert {:error, :device_sync_failed} =
             DeviceDiscoveryIngestor.ingest(payload, %{},
               actor: :actor,
               device_sync: fn _updates, _context -> {:error, :device_sync_failed} end,
               membership_sync: fn _payload, _context ->
                 send(parent, :unexpected_membership_sync)
                 :ok
               end
             )

    refute_received :unexpected_membership_sync
  end

  test "complete empty aggregates can reconcile absence without a device write" do
    parent = self()

    payload = %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => []
        }
      ]
    }

    assert :ok =
             DeviceDiscoveryIngestor.ingest(payload, %{},
               actor: :actor,
               device_sync: fn _updates, _context ->
                 send(parent, :unexpected_device_sync)
                 :ok
               end,
               membership_sync: fn ^payload, %{actor: :actor} ->
                 send(parent, :empty_membership_sync)
                 :ok
               end
             )

    refute_received :unexpected_device_sync
    assert_receive :empty_membership_sync
  end

  describe "an AWX observation older than the controller's recorded generation" do
    @controller_id "11111111-2222-4333-8444-555555555555"
    @superseded {:stale_awx_membership_generation, @controller_id, 10, 20}

    test "returns {:settled, :stale_awx_membership_generation, metadata} instead of failing into redelivery" do
      parent = self()

      assert {:settled, :stale_awx_membership_generation,
              %{
                controller_id: @controller_id,
                source_generation: 10,
                recorded_generation: 20
              }} =
               DeviceDiscoveryIngestor.ingest(
                 %{"device_discovery" => [versioned_awx_envelope()]},
                 %{},
                 actor: :actor,
                 membership_transaction: fn [%{controller_id: @controller_id}], _ingest ->
                   {:ok, {:superseded, [@superseded]}}
                 end,
                 emit_state_events: fn _events -> send(parent, :unexpected_state_events) end,
                 retire_absent: fn _controller_id -> send(parent, :unexpected_retirement) end
               )

      refute_received :unexpected_state_events
      refute_received :unexpected_retirement
    end

    test "is fenced when its envelope inherits the AWX source from the payload" do
      parent = self()

      assert {:settled, :stale_awx_membership_generation,
              %{
                controller_id: @controller_id,
                source_generation: 10,
                recorded_generation: 20
              }} =
               DeviceDiscoveryIngestor.ingest(
                 %{
                   "source" => "awx",
                   "device_discovery" => [Map.delete(versioned_awx_envelope(), "source")]
                 },
                 %{},
                 actor: :actor,
                 membership_transaction: fn [%{controller_id: @controller_id}], _ingest ->
                   {:ok, {:superseded, [@superseded]}}
                 end,
                 emit_state_events: fn _events -> send(parent, :unexpected_state_events) end,
                 retire_absent: fn _controller_id -> send(parent, :unexpected_retirement) end
               )

      refute_received :unexpected_state_events
      refute_received :unexpected_retirement
    end

    test "refuses when its payload carries another envelope that was not ruled on" do
      other_source = %{
        "schema" => "serviceradar.device_discovery.v1",
        "source" => "synthetic-inventory",
        "devices" => [%{"device_id" => "synthetic:host:1", "hostname" => "host02.example.com"}]
      }

      assert {:refused, :mixed_superseded_awx_observation,
              %{
                controller_id: @controller_id,
                source_generation: 10,
                recorded_generation: 20
              }} =
               DeviceDiscoveryIngestor.ingest(
                 %{"device_discovery" => [versioned_awx_envelope(), other_source]},
                 %{},
                 actor: :actor,
                 membership_transaction: fn [_aggregate], _ingest ->
                   {:ok, {:superseded, [@superseded]}}
                 end
               )
    end

    defp versioned_awx_envelope do
      %{
        "schema" => "serviceradar.device_discovery.v1",
        "source" => "awx",
        "observed_at" => "2031-01-02T03:04:15.000000Z",
        "collection_id" => "synthetic-observation-10",
        "metadata" => %{
          "controller_id" => @controller_id,
          "source_generation" => 10,
          "source_fingerprint" => "sha256:" <> String.duplicate("1", 64),
          "complete" => true
        },
        "devices" => []
      }
    end
  end

  describe "proxmox canonical identity metadata passthrough" do
    alias ServiceRadar.Inventory.IdentityReconciler
    alias ServiceRadar.Inventory.Sync.Normalize

    # Locks in the cross-language contract the proxmox wasm plugin's discovery
    # envelope now relies on: a device carrying the canonical v2 integration_id,
    # every configured NIC MAC, and lookup-only legacy bridges must flow through
    # into resolvable strong identifiers, so a renamed / multi-NIC proxmox guest
    # reconciles onto ONE device instead of a name-keyed duplicate.
    test "carries v2 integration_id, all MACs, and legacy bridges into strong identifiers" do
      parent = self()

      payload = %{
        "status" => "OK",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "proxmox",
            "devices" => [
              %{
                "device_id" => "proxmox:qemu:100",
                "hostname" => "web01",
                "ip" => "192.168.2.15",
                "mac" => "BC:24:11:76:DF:7E",
                "type" => "vm",
                "metadata" => %{
                  "integration_id" => "proxmox:v2:lab:vm:100",
                  "mac_addresses" => ["BC:24:11:76:DF:7E", "BC:24:11:AA:BB:CC"],
                  "legacy_integration_ids" => [
                    "proxmox:guest:pve-a:qemu:100",
                    "proxmox:vm:100",
                    "proxmox:vm:qemu/100"
                  ]
                }
              }
            ]
          }
        ]
      }

      assert :ok =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
                 actor: :actor,
                 device_sync: fn updates, _context ->
                   send(parent, {:device_sync, updates})
                   :ok
                 end
               )

      assert_receive {:device_sync, [update]}

      # The plugin's canonical id wins over the ingestor's name-based fallback.
      assert update["metadata"]["integration_id"] == "proxmox:v2:lab:vm:100"
      assert update["metadata"]["mac_addresses"] == ["BC:24:11:76:DF:7E", "BC:24:11:AA:BB:CC"]
      assert "proxmox:vm:100" in update["metadata"]["legacy_integration_ids"]

      ids =
        update
        |> Normalize.normalize_update()
        |> IdentityReconciler.extract_strong_identifiers()

      assert ids.integration_id == "proxmox:v2:lab:vm:100"
      assert Enum.sort(ids.macs) == Enum.sort(["BC241176DF7E", "BC2411AABBCC"])
      assert "proxmox:vm:100" in ids.legacy_integration_ids
      assert "proxmox:guest:pve-a:qemu:100" in ids.legacy_integration_ids
    end
  end

  describe "AWX ansible_host IP recovery" do
    alias ServiceRadar.Inventory.IdentityReconciler
    alias ServiceRadar.Inventory.Sync.Normalize

    defp ingest_awx_host(device) do
      parent = self()

      payload = %{
        "status" => "OK",
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [device]
          }
        ]
      }

      assert :ok =
               DeviceDiscoveryIngestor.ingest(payload, %{partition: "default"},
                 actor: :actor,
                 device_sync: fn updates, _context ->
                   send(parent, {:device_sync, updates})
                   :ok
                 end
               )

      assert_receive {:device_sync, [update]}
      update
    end

    # Current plugin payload: `1856332974` stopped emitting `metadata.awx.variables`
    # (secret-capable) and stamps the extracted value on `metadata.awx.ansible_host`.
    # `ip` is blank when the plugin could not copy that value onto the device IP
    # field. Recovery that only reads `variables` never fires on this shape.
    test "recovers the canonical IP from metadata.awx.ansible_host when ip is blank" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:42",
          "hostname" => "alma-test",
          "ip" => "",
          "type" => "host",
          "role" => "ansible_host",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:42",
            "awx" => %{
              "controller_id" => "ctrl-1",
              "host_id" => 42,
              "host_name" => "alma-test",
              "ansible_host" => "192.168.2.235"
            }
          }
        })

      assert update["ip"] == "192.168.2.235"

      ids =
        update
        |> Normalize.normalize_update()
        |> IdentityReconciler.extract_strong_identifiers()

      assert ids.ip == "192.168.2.235"
      assert ids.integration_id == "awx:v2:ctrl-1:host:42"
    end

    test "does not treat a DNS metadata.awx.ansible_host as an IP" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:100",
          "hostname" => "freebsd-01",
          "ip" => "",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:100",
            "awx" => %{"ansible_host" => "freebsd-01.lab.example.com"}
          }
        })

      assert is_nil(update["ip"])
    end

    # Older in-flight payloads still wrap ansible_host in a stringified
    # `variables` blob. Keep recovering from that shape until those are gone.
    @awx_variables_json ~s({"ansible_host": "192.168.2.235", ) <>
                          ~s("proxmox_agent_interfaces": [{"name": "eth0", ) <>
                          ~s("ip_addresses": ["192.168.2.235/24"]}], "ansible_user": "root"})

    test "recovers the canonical IP from ansible_host in stringified variables" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:42",
          "hostname" => "alma-test",
          "type" => "host",
          "role" => "ansible_host",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:42",
            "awx" => %{
              "controller_id" => "ctrl-1",
              "host_id" => 42,
              "host_name" => "alma-test",
              "variables" => @awx_variables_json
            }
          }
        })

      # The decoded ansible_host becomes the device's canonical IP...
      assert update["ip"] == "192.168.2.235"

      # ...and flows into the SAME strong-identifier/reconciliation path other
      # sources use, so DIRE resolves the AWX device against same-IP hosts.
      ids =
        update
        |> Normalize.normalize_update()
        |> IdentityReconciler.extract_strong_identifiers()

      assert ids.ip == "192.168.2.235"
      assert ids.integration_id == "awx:v2:ctrl-1:host:42"
      refute Map.has_key?(update["metadata"]["awx"], "variables")
    end

    test "recovers ansible_host from the legacy ansible_ssh_host key" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:43",
          "hostname" => "ns01",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:43",
            "awx" => %{"variables" => ~s({"ansible_ssh_host": "192.168.2.44"})}
          }
        })

      assert update["ip"] == "192.168.2.44"
    end

    test "does not fabricate an IP for a host with no ansible_host" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:99",
          "hostname" => "localhost",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:99",
            "awx" => %{"variables" => ~s({"ansible_connection": "local"})}
          }
        })

      assert is_nil(update["ip"])
    end

    test "does not treat a non-IP ansible_host as an IP" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:100",
          "hostname" => "freebsd-01",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:100",
            "awx" => %{"variables" => ~s({"ansible_host": "freebsd-01.lab.example.com"})}
          }
        })

      assert is_nil(update["ip"])
    end

    test "prefers an explicit device ip over the ansible_host fallback" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:101",
          "hostname" => "dusk01",
          "ip" => "10.9.9.9",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:101",
            "awx" => %{"variables" => @awx_variables_json}
          }
        })

      assert update["ip"] == "10.9.9.9"
    end

    test "tolerates a malformed variables blob without crashing" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:102",
          "hostname" => "broken-01",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:102",
            "awx" => %{"variables" => "not-json: [oops"}
          }
        })

      assert is_nil(update["ip"])
    end

    test "recovers ansible_host and proxmox link fields from top-level metadata and YAML variables" do
      update =
        ingest_awx_host(%{
          "device_id" => "awx:ctrl-1:host:103",
          "hostname" => "guest-103",
          "metadata" => %{
            "integration_id" => "awx:v2:ctrl-1:host:103",
            "variables" =>
              "---\nansible_host: 192.0.2.103\nproxmox_vmid: 103\nproxmox_node: pve-01\nproxmox_vmtype: qemu\n"
          }
        })

      assert update["ip"] == "192.0.2.103"
      assert update["metadata"]["awx"]["proxmox_vmid"] == 103
      assert update["metadata"]["awx"]["proxmox_node"] == "pve-01"
      assert update["metadata"]["awx"]["proxmox_vmtype"] == "qemu"
      refute Map.has_key?(update["metadata"], "variables")
    end

    test "sanitize_awx_payload derives admissible MACs and Proxmox fields before dropping raw variables" do
      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-104",
                "variables" => "secret_token: do-not-persist\n",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:104",
                  "legacy_integration_ids" => ["awx:host:guest-104"],
                  "variables" => "secret_password: nope\n",
                  "awx" => %{
                    "controller_id" => "ctrl-1",
                    "inventory_id" => 7,
                    "host_id" => 104,
                    "host_name" => "guest-104",
                    "variables" =>
                      ~s({"ansible_host":"192.0.2.104","proxmox_vmid":104,"proxmox_node":"pve-01","proxmox_net0":"virtio=00:00:5E:00:53:14","proxmox_net1":"virtio=02:00:5E:00:53:15","ansible_password":"secret"})
                  }
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      refute Map.has_key?(device, "variables")
      meta = device["metadata"]
      refute Map.has_key?(meta, "variables")
      refute Map.has_key?(meta, "legacy_integration_ids")
      refute Map.has_key?(meta["awx"], "variables")
      assert meta["mac_addresses"] == ["00005E005314"]
      assert meta["awx"]["ansible_host"] == "192.0.2.104"
      assert meta["awx"]["proxmox_vmid"] == 104
      assert meta["awx"]["proxmox_node"] == "pve-01"
      assert meta["awx_memberships"]["ctrl-1:7:104"]["host_id"] == 104
    end

    test "sanitize_awx_payload reads YAML Proxmox evidence without its inline comments" do
      variables = """
      ---
      ansible_host: 192.0.2.106
      proxmox_vmid: 106 # guest
      proxmox_node: pve-01 # node
      proxmox_vmtype: "qemu" # type
      proxmox_net0: virtio=00:00:5E:00:53:20,bridge=vmbr0 # was 00:00:5E:00:53:21
      """

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-106",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:106",
                  "awx" => %{
                    "controller_id" => "ctrl-1",
                    "inventory_id" => 7,
                    "host_id" => 106,
                    "host_name" => "guest-106",
                    "variables" => variables
                  }
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      meta = device["metadata"]
      assert meta["awx"]["proxmox_vmid"] == 106
      assert meta["awx"]["proxmox_node"] == "pve-01"
      assert meta["awx"]["proxmox_vmtype"] == "qemu"
      assert meta["mac_addresses"] == ["00005E005320"]
      refute inspect(meta) =~ ~r/00:?00:?5E:?00:?53:?21/i
    end

    test "sanitize_awx_payload ignores identity keys nested under another YAML mapping" do
      variables = """
      ---
      ansible_host: 192.0.2.107
      backup:
        ansible_host: 192.0.2.207
        proxmox_vmid: 207
        proxmox_node: pve-09
        proxmox_net0: virtio=00:00:5E:00:53:27,bridge=vmbr0
      """

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-107",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:107",
                  "awx" => %{
                    "controller_id" => "ctrl-1",
                    "inventory_id" => 7,
                    "host_id" => 107,
                    "host_name" => "guest-107",
                    "variables" => variables
                  }
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      meta = device["metadata"]
      assert meta["awx"]["ansible_host"] == "192.0.2.107"
      assert meta["awx_memberships"]["ctrl-1:7:107"]["ansible_host"] == "192.0.2.107"
      refute Map.has_key?(meta["awx"], "proxmox_vmid")
      refute Map.has_key?(meta["awx"], "proxmox_node")
      assert meta["mac_addresses"] in [nil, []]
      refute inspect(meta) =~ ~r/00:?00:?5E:?00:?53:?27/i
    end

    test "sanitize_awx_payload reads an indented mapping after a commented document marker" do
      variables =
        "--- # inventory\n  proxmox_vmid: 209\n  proxmox_node: pve-01\n" <>
          "  ansible_host: 192.0.2.109\n  proxmox_net0: virtio=00:00:5E:00:53:29,bridge=vmbr0\n"

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-109",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:109",
                  "awx" => %{
                    "controller_id" => "ctrl-1",
                    "inventory_id" => 7,
                    "host_id" => 109,
                    "host_name" => "guest-109",
                    "variables" => variables
                  }
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      meta = device["metadata"]
      assert meta["awx"]["ansible_host"] == "192.0.2.109"
      assert meta["awx"]["proxmox_vmid"] == 209
      assert meta["awx"]["proxmox_node"] == "pve-01"
      assert meta["mac_addresses"] == ["00005E005329"]
    end

    test "sanitize_awx_payload reads a uniformly indented root YAML mapping" do
      variables =
        "  proxmox_net0: virtio=00:00:5E:00:53:28,bridge=vmbr0\n" <>
          "  proxmox_vmid: 208\n  proxmox_node: pve-01\n  ansible_host: 192.0.2.108\n" <>
          "  backup:\n    ansible_host: 192.0.2.208\n    proxmox_vmid: 999\n"

      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-108",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:108",
                  "awx" => %{
                    "controller_id" => "ctrl-1",
                    "inventory_id" => 7,
                    "host_id" => 108,
                    "host_name" => "guest-108",
                    "variables" => variables
                  }
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      meta = device["metadata"]
      assert meta["awx"]["ansible_host"] == "192.0.2.108"
      assert meta["awx_memberships"]["ctrl-1:7:108"]["ansible_host"] == "192.0.2.108"
      assert meta["awx"]["proxmox_vmid"] == 208
      assert meta["awx"]["proxmox_node"] == "pve-01"
      assert meta["mac_addresses"] == ["00005E005328"]
    end

    test "sanitize_awx_payload leaves a non-map AWX block for validation instead of raising" do
      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-111",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:111",
                  "awx" => "invalid"
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      refute is_map(device["metadata"]["awx"])
      refute Map.has_key?(device["metadata"], "awx_memberships")
    end

    test "sanitize_awx_payload fills blank AWX fields from the raw variables it drops" do
      payload = %{
        "device_discovery" => [
          %{
            "schema" => "serviceradar.device_discovery.v1",
            "source" => "awx",
            "devices" => [
              %{
                "hostname" => "guest-105",
                "metadata" => %{
                  "integration_id" => "awx:v2:ctrl-1:host:105",
                  "awx" => %{
                    "controller_id" => "ctrl-1",
                    "inventory_id" => 7,
                    "host_id" => 105,
                    "host_name" => "guest-105",
                    "ansible_host" => "",
                    "proxmox_node" => "  ",
                    "variables" => ~s({"ansible_host":"192.0.2.105","proxmox_node":"pve-02"})
                  }
                }
              }
            ]
          }
        ]
      }

      [device] =
        payload
        |> DeviceDiscoveryIngestor.sanitize_awx_payload()
        |> get_in(["device_discovery", Access.at(0), "devices"])

      awx = device["metadata"]["awx"]
      refute Map.has_key?(awx, "variables")
      assert awx["ansible_host"] == "192.0.2.105"
      assert awx["proxmox_node"] == "pve-02"
    end

    for key <- ["ansible_host", "ansible_ssh_host"],
        {style, scalar} <- [
          {"plain", "192.0.2.10 # management"},
          {"double-quoted", ~s("192.0.2.10" # management)},
          {"double-quoted bare", ~s("192.0.2.10")},
          {"single-quoted", "'192.0.2.10' # management"},
          {"single-quoted bare", "'192.0.2.10'"}
        ] do
      test "sanitize_awx_payload reads a #{style} YAML #{key}" do
        variables = "---\n#{unquote(key)}: #{unquote(scalar)}\nproxmox_node: pve-02\n"

        payload = %{
          "device_discovery" => [
            %{
              "schema" => "serviceradar.device_discovery.v1",
              "source" => "awx",
              "devices" => [
                %{
                  "hostname" => "guest-110",
                  "metadata" => %{
                    "integration_id" => "awx:v2:ctrl-1:host:110",
                    "awx" => %{
                      "controller_id" => "ctrl-1",
                      "inventory_id" => 7,
                      "host_id" => 110,
                      "host_name" => "guest-110",
                      "variables" => variables
                    }
                  }
                }
              ]
            }
          ]
        }

        [device] =
          payload
          |> DeviceDiscoveryIngestor.sanitize_awx_payload()
          |> get_in(["device_discovery", Access.at(0), "devices"])

        awx = device["metadata"]["awx"]
        refute Map.has_key?(awx, "variables")
        assert awx["ansible_host"] == "192.0.2.10"
        membership = device["metadata"]["awx_memberships"]["ctrl-1:7:110"]
        assert membership["ansible_host"] == "192.0.2.10"
      end
    end
  end

  defp awx_payload_with_device do
    %{
      "device_discovery" => [
        %{
          "schema" => "serviceradar.device_discovery.v1",
          "source" => "awx",
          "devices" => [
            %{
              "device_id" => "awx:controller:host:100",
              "hostname" => "node-1",
              "metadata" => %{"integration_id" => "awx:v2:controller:host:100"}
            }
          ]
        }
      ]
    }
  end
end
