defmodule ServiceRadar.Inventory.SyncIngestorVendorTypeTest do
  use ServiceRadar.DataCase, async: false

  import ExUnit.CaptureLog

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Inventory.DeduplicationTask
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadar.Inventory.DeviceHostnameRdns
  alias ServiceRadar.Inventory.IdentityDecision
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Inventory.Sync.DeviceRecords
  alias ServiceRadar.Inventory.Sync.DeviceWrites
  alias ServiceRadar.Inventory.Sync.Normalize
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.Plugins.PluginInputPayloadBuilder
  alias ServiceRadar.Repo

  require Ash.Query

  setup_all do
    previous_rules_dir =
      Application.fetch_env(:serviceradar_core, :device_enrichment_rules_dir)

    test_rules_dir = Path.join(System.tmp_dir!(), "serviceradar-device-rules-empty")
    File.mkdir_p!(test_rules_dir)
    Application.put_env(:serviceradar_core, :device_enrichment_rules_dir, test_rules_dir)
    DeviceEnrichmentRules.reload()
    ServiceRadar.TestSupport.start_core!()

    on_exit(fn ->
      restore_env_snapshot(:device_enrichment_rules_dir, previous_rules_dir)
      DeviceEnrichmentRules.reload()
    end)

    :ok
  end

  setup do
    ensure_inventory_rollup_schema!()
    actor = SystemActor.system(:sync_ingestor_vendor_type_test)
    {:ok, actor: actor}
  end

  test "infers Ubiquiti vendor from sys_object_id", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "u6lr-test",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.41112",
        "sys_descr" => "U6-LR 6.7.31.15618"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "Ubiquiti"
  end

  test "infers Ubiquiti vendor from UBNT sysDescr token", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "ubnt-switch-test",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10",
        "sys_descr" => "Linux UBNT 3.18.24 #0 Thu Aug 30 12:10:54 2018 mips"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "Ubiquiti"
  end

  test "infers router type from UDM sysDescr", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "farm01",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10",
        "sys_descr" => "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Router"
    assert device.type_id == 12
  end

  test "classifies Proxmox nodes as hypervisors from device_role metadata", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "pve-#{System.unique_integer([:positive])}",
      "source" => "proxmox-api",
      "metadata" => %{
        "device_role" => "hypervisor",
        "virtualization_node" => "pve01"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Hypervisor"
    assert device.type_id == 99
    assert device.metadata["device_role"] == "hypervisor"
  end

  test "classifies Proxmox VM and LXC guests as virtual devices", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "guest-#{System.unique_integer([:positive])}",
      "source" => "proxmox-api",
      "metadata" => %{
        "device_role" => "virtual-guest",
        "virtualization_guest_type" => "qemu"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Virtual"
    assert device.type_id == 6
  end

  test "infers switch type from USW sysDescr", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "USWPro24",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.4413",
        "sys_descr" => "USW-Pro-24, 7.2.123.16565, Linux 3.6.5"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Switch"
    assert device.type_id == 10
  end

  test "infers switch type from sys_name and ip_forwarding when sysDescr is generic", %{
    actor: actor
  } do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "switch-generic-test",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10",
        "sys_descr" => "Linux UBNT 3.18.24 #0 Thu Aug 30 12:10:54 2018 mips",
        "sys_name" => "USW16PoE",
        "ip_forwarding" => "2"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Switch"
    assert device.type_id == 10
  end

  test "infers router type from sys_name plus forwarding", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "router-generic-test",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10",
        "sys_descr" => "Linux UBNT 4.19",
        "sys_name" => "UDM-Pro-Max",
        "ip_forwarding" => "1"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Router"
    assert device.type_id == 12
  end

  test "infers access point type from U6 sysDescr", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "U6LR",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.41112",
        "sys_descr" => "U6-LR 6.7.31.15618"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Access Point"
    assert device.type_id == 99
  end

  test "normalizes top-level snmp_fingerprint into metadata and enrichment context", %{
    actor: actor
  } do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "farm01",
      "source" => "mapper",
      "metadata" => %{},
      "snmp_fingerprint" => %{
        "system" => %{
          "sys_name" => "farm01",
          "sys_descr" => "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324",
          "sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10",
          "sys_contact" => "Network Operations",
          "sys_location" => "HQ",
          "ip_forwarding" => 1
        },
        "bridge" => %{
          "bridge_base_mac" => "F4:92:BF:75:C7:2B",
          "bridge_port_count" => 8,
          "stp_forwarding_port_count" => 6
        }
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "Ubiquiti"
    assert device.type == "Router"
    assert device.metadata["sys_object_id"] == ".1.3.6.1.4.1.8072.3.2.10"
    assert device.metadata["ip_forwarding"] == "1"
    assert device.metadata["bridge_base_mac"] == "F4:92:BF:75:C7:2B"
    assert device.metadata["snmp_name"] == "farm01"
    assert device.metadata["snmp_owner"] == "Network Operations"
    assert device.metadata["snmp_location"] == "HQ"

    assert device.metadata["snmp_description"] ==
             "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"

    assert is_map(device.metadata["snmp_fingerprint"])
    assert device.owner == %{"name" => "Network Operations"}
  end

  test "maps Armis SDK inventory fields into OCSF device fields", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "mac" => "00:11:22:33:44:55",
      "hostname" => "axis-camera-01",
      "source" => "armis",
      "type" => "Camera",
      "vendor_name" => "Axis Communications",
      "model" => "P1375",
      "risk_score" => 72,
      "os" => %{"name" => "Linux", "version" => "5.15"},
      "network_interfaces" => [
        %{
          "name" => "eth0",
          "alias" => "OT uplink",
          "mac_address" => "00:11:22:33:44:55",
          "ipv4_address" => ip,
          "type" => "Ethernet",
          "vlan" => 100
        }
      ],
      "metadata" => %{
        "integration_id" => "armis-sdk-#{System.unique_integer([:positive])}",
        "integration_type" => "armis",
        "type" => "Camera",
        "boundaries" => Jason.encode!([%{"id" => 7, "name" => "All OT Boundaries"}]),
        "brand" => "Axis Communications",
        "serial_number" => "SN-123",
        "query_label" => "managed"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Camera"
    assert device.type_id == 99
    assert device.vendor_name == "Axis Communications"
    assert device.model == "P1375"
    assert device.risk_score == 72
    assert device.risk_level == "High"
    assert device.os == %{"name" => "Linux", "version" => "5.15"}
    assert device.hw_info == %{"serial_number" => "SN-123"}
    assert [%{"name" => "eth0"}] = device.network_interfaces
    assert device.is_managed == true
    assert device.is_active == true
    assert device.metadata["query_label"] == "managed"
    assert device.metadata["boundary_names"] == "All OT Boundaries"

    interfaces =
      Interface
      |> Ash.Query.for_read(:by_device, %{device_id: device.uid})
      |> Ash.read!(actor: actor, authorize?: false)

    assert [interface] = interfaces
    assert interface.if_name == "eth0"
    assert interface.if_alias == "OT uplink"
    assert interface.if_phys_address == "00:11:22:33:44:55"
    assert interface.ip_addresses == [ip]
    assert interface.if_type_name == "Ethernet"
    assert interface.interface_kind == "physical"
    assert interface.metadata["vlan"] == "100"
  end

  test "promotes Armis metadata device type into OCSF type fields", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "armis-tablet-#{System.unique_integer([:positive])}",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => "armis-tablet-#{System.unique_integer([:positive])}",
        "integration_type" => "armis",
        "armis_type" => "Tablet",
        "armis_category" => "Mobile Device",
        "brand" => "D-Link"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Tablet"
    assert device.type_id == 4
    assert device.vendor_name == "D-Link"
    assert device.metadata["armis_category"] == "Mobile Device"
  end

  @tag :visibility
  test "enriches an Armis-imported device from passive netprobe fingerprint evidence", %{
    actor: actor
  } do
    ip = unique_ip()
    armis_id = "armis-passive-#{System.unique_integer([:positive])}"

    armis_update = %{
      "ip" => ip,
      "mac" => unique_mac(),
      "hostname" => "armis-passive-host",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => armis_id,
        "integration_type" => "armis",
        "armis_device_id" => armis_id,
        "type" => "Unknown",
        "manufacturer" => "Example Hardware Co"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([armis_update], actor: actor)
    armis_device = fetch_device_by_ip!(actor, ip)

    passive_update = %{
      "ip" => ip,
      "source" => "passive-netprobe",
      "metadata" => %{
        "passive_fingerprint.source" => "passive-netprobe",
        "passive_fingerprint.profile_id" => "linux-hosts",
        "passive_fingerprint.profile_name" => "Linux Hosts",
        "passive_fingerprint.interface" => "eth0",
        "passive_fingerprint.observed_at" => "2026-05-27T14:30:01Z",
        "passive_fingerprint.tcp.signature" => "64240:64:1:60:M1460,S,T,N,W7",
        "passive_fingerprint.tcp.os_family" => "linux",
        "passive_fingerprint.tcp.os_name" => "Linux 5.x",
        "passive_fingerprint.tcp.confidence" => "0.92",
        "_alias_last_seen_ip" => ip,
        "ip_alias:#{ip}" => "2026-05-27T14:30:01Z"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([passive_update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.uid == armis_device.uid
    assert "armis" in device.discovery_sources
    assert "passive-netprobe" in device.discovery_sources
    # The fingerprint names an operating system, which is not vendor evidence:
    # the integration's vendor stays, and Linux lands in the OS fields below.
    assert device.vendor_name == "Example Hardware Co"
    assert device.type == "Server"
    assert device.type_id == 1
    assert device.metadata["armis_device_id"] == armis_id
    assert device.metadata["classification_rule_id"] == "passive-fingerprint-linux-host"

    assert device.metadata["passive_fingerprint"]["tcp"]["signature"] ==
             "64240:64:1:60:M1460,S,T,N,W7"

    assert device.metadata["passive_fingerprint"]["tcp"]["source"] == "passive-netprobe"
    assert device.os["passive_fingerprint"]["family"] == "linux"
    assert device.os["passive_fingerprint"]["version"] == "Linux 5.x"
  end

  @tag :visibility
  test "normalizes passive netprobe DPI evidence onto canonical device metadata", %{actor: actor} do
    ip = unique_ip()

    # DPI is enrichment-only: it describes whatever is at an address, it does not
    # establish that anything is there, so it cannot mint the device it lands on.
    # This test is about metadata normalization, so give it a device to normalize
    # onto. See SourcePolicy.enrichment_only_source?/1.
    seed_id = "dpi-seed-#{System.unique_integer([:positive])}"

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "mac" => unique_mac(),
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => seed_id,
                     "integration_type" => "armis",
                     "armis_device_id" => seed_id
                   }
                 }
               ],
               actor: actor
             )

    dpi_update = %{
      "ip" => ip,
      "source" => "passive-netprobe",
      "metadata" => %{
        "dpi.source" => "passive-netprobe",
        "dpi.profile_id" => "dpi-hosts",
        "dpi.interface" => "eth0",
        "dpi.protocol" => "dns",
        "dpi.dns.count" => "1",
        "dpi.dns.confidence" => "0.920",
        "dpi.dns.last_observed_at" => "2026-05-27T14:30:01Z",
        "_alias_last_seen_ip" => ip,
        "ip_alias:#{ip}" => "2026-05-27T14:30:01Z"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([dpi_update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert "passive-netprobe" in device.discovery_sources

    assert device.metadata["dpi"]["dns"] == %{
             "count" => 1,
             "confidence" => 0.92,
             "last_observed_at" => "2026-05-27T14:30:01Z"
           }

    refute Map.has_key?(device.metadata["dpi"]["dns"], "source_port")
    refute Map.has_key?(device.metadata["dpi"]["dns"], "destination_port")
  end

  @tag :visibility
  test "normalizes sweep active banner fingerprint onto canonical device metadata and os", %{
    actor: actor
  } do
    ip = unique_seeded_ip("active-fingerprint-#{Ash.UUID.generate()}")

    active_update = %{
      "ip" => ip,
      "source" => "sweep_active",
      "metadata" => %{
        "active_fingerprint.source" => "sweep_active",
        "active_fingerprint.observed_at" => "2026-05-28T12:00:00Z",
        "active_fingerprint.os.name" => "Ubuntu Linux",
        "active_fingerprint.os.version_range" => "22.04",
        "active_fingerprint.os.family" => "linux",
        "active_fingerprint.os.confidence" => "0.86",
        "active_fingerprint.recog.ssh.product" => "OpenSSH",
        "active_fingerprint.recog.ssh.version" => "8.9",
        "active_fingerprint.recog.ssh.os_family" => "linux"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([active_update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert "sweep_active" in device.discovery_sources

    assert device.metadata["active_fingerprint"]["recog"]["ssh"] == %{
             "product" => "OpenSSH",
             "version" => "8.9",
             "os_family" => "linux"
           }

    assert device.os["active_fingerprint"] == %{
             "name" => "Ubuntu Linux",
             "version_range" => "22.04",
             "family" => "linux",
             "confidence" => 0.86,
             "source" => "serviceradar-sweep-active",
             "observed_at" => "2026-05-28T12:00:00Z"
           }
  end

  test "replaces placeholder type with integration metadata alias", %{actor: actor} do
    # The two updates share the integration_id (legitimate identity); a bare
    # shared IP is intentionally NOT enough to adopt an existing device.
    ip = unique_ip()
    integration_id = "armis-camera-#{System.unique_integer([:positive])}"

    placeholder_update = %{
      "ip" => ip,
      "hostname" => "legacy-unknown-camera",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "armis",
        "type" => "Unknown"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([placeholder_update], actor: actor)
    placeholder_device = fetch_device_by_ip!(actor, ip)
    assert placeholder_device.type in ["Unknown", nil]

    update = %{
      "ip" => ip,
      "hostname" => "legacy-unknown-camera",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "armis",
        "type" => "Unknown",
        "armis_type" => "IP Cameras",
        "armis_category" => "Cameras",
        "brand" => "Axis Communications"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.uid == placeholder_device.uid
    assert device.type == "IP Cameras"
    assert device.type_id == 99
    assert device.vendor_name == "Axis Communications"
    assert device.metadata["type"] == "IP Cameras"
    assert device.metadata["device_type"] == "IP Cameras"
  end

  test "promotes common integration aliases into canonical inventory fields", %{actor: actor} do
    cases = [
      {"netbox", %{"netbox_device_type" => "Firewall", "manufacturer" => "Palo Alto Networks"},
       "Firewall", 9, "Palo Alto Networks", "Firewall"},
      {"ansible", %{"ansible_device_type" => "Server", "vendor" => "Dell"}, "Server", 1, "Dell",
       "Server"},
      {"proxmox", %{"proxmox_type" => "virtual_machine", "model_name" => "qemu"}, "Virtual", 6,
       nil, "virtual_machine"}
    ]

    for {source, metadata, expected_type, expected_type_id, expected_vendor,
         expected_metadata_type} <-
          cases do
      ip = unique_ip()

      update = %{
        "ip" => ip,
        "hostname" => "#{source}-alias-#{System.unique_integer([:positive])}",
        "source" => source,
        "metadata" =>
          Map.merge(metadata, %{
            "integration_id" => "#{source}-#{System.unique_integer([:positive])}",
            "integration_type" => source
          })
      }

      assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

      device = fetch_device_by_ip!(actor, ip)
      assert device.type == expected_type
      assert device.type_id == expected_type_id
      assert device.metadata["type"] == expected_metadata_type
      assert device.metadata["device_type"] == expected_metadata_type

      if expected_vendor do
        assert device.vendor_name == expected_vendor
      end
    end
  end

  test "an integration does not overwrite a manually set device type", %{actor: actor} do
    ip = "203.0.113.242"
    integration_id = "armis-manual-type-#{System.unique_integer([:positive])}"

    # Seeded the way the CSV importer seeds it: source "manual", operator-chosen
    # type. A "Router" is used rather than "kiosk" so type_id carries a known,
    # non-catch-all value and the assertion below can tell the two apart.
    # Both writes carry one MAC, which joins them: a hostname is not identity.
    manual = %{
      "ip" => ip,
      "hostname" => "manual-type-test",
      "mac" => "00:00:5e:00:53:61",
      "source" => "manual",
      "type" => "Router"
    }

    assert :ok = SyncIngestor.ingest_updates([manual], actor: actor)

    seeded = fetch_device_by_ip!(actor, ip)
    assert seeded.type == "Router"
    assert "manual" in seeded.discovery_sources

    # Armis then reports its own inventory category for the same address. This
    # is the shape that overwrote operator-chosen types on hand-imported
    # devices: an unrecognised vendor category passed through verbatim with the
    # type_id 99 catch-all.
    armis = %{
      "ip" => ip,
      "hostname" => "manual-type-test",
      "mac" => "00:00:5e:00:53:61",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "armis",
        "armis_category" => "Vending Machines"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([armis], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Router"
    assert device.type_id == seeded.type_id
    # The sync still landed -- it is the type alone that is refused.
    assert "armis" in device.discovery_sources
  end

  test "a manually typed device keeps a type the type table does not know", %{actor: actor} do
    ip = "203.0.113.244"

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "host06.example.com",
                   "mac" => "00:00:5e:00:53:63",
                   "source" => "manual",
                   "type" => "kiosk"
                 }
               ],
               actor: actor
             )

    assert fetch_device_by_ip!(actor, ip).type == "kiosk"

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "host06.example.com",
                   "mac" => "00:00:5e:00:53:63",
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => "armis-kiosk-#{System.unique_integer([:positive])}",
                     "integration_type" => "armis",
                     "armis_category" => "Vending Machines"
                   }
                 }
               ],
               actor: actor
             )

    # The whole point: `in:devices type:kiosk` has to keep matching this row.
    assert fetch_device_by_ip!(actor, ip).type == "kiosk"
  end

  test "a second integration at the same tier keeps the type the first recorded", %{
    actor: actor
  } do
    ip = unique_ip()

    # Both are platform inventories, so their types share a tier, and a different
    # source at the same tier keeps the recorded value until something strictly
    # stronger writes (fix-device-attribute-source-precedence, decision 6): two
    # integrations that disagree must not flip the type on every cycle.
    #
    # Both writes carry one MAC, which joins them into one device. Their shared
    # hostname would not: a hostname is not identity
    # (stop-name-as-identity-evidence), so without the MAC the armis record
    # would be written as a device of its own.
    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "integration-type-test",
                   "mac" => "00:00:5e:00:53:70",
                   "source" => "netbox",
                   "metadata" => %{
                     "integration_id" =>
                       "netbox:source-a:device:netbox-reclass-#{System.unique_integer([:positive])}",
                     "integration_type" => "netbox",
                     "netbox_device_type" => "Switch"
                   }
                 }
               ],
               actor: actor
             )

    assert fetch_device_by_ip!(actor, ip).type == "Switch"

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "integration-type-test",
                   "mac" => "00:00:5e:00:53:70",
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => "armis-reclass-#{System.unique_integer([:positive])}",
                     "integration_type" => "armis",
                     "armis_type" => "Tablet"
                   }
                 }
               ],
               actor: actor
             )

    reclassified = fetch_device_by_ip!(actor, ip)
    assert reclassified.type == "Switch"

    # One device, not two: the armis write landed on the netbox row through the
    # shared MAC rather than forking.
    assert "netbox" in reclassified.discovery_sources
    assert "armis" in reclassified.discovery_sources
  end

  test "a later strong integration with an agreeing hostname is written as its own device and reviewed",
       %{actor: actor} do
    # The reverse arrival order of the test above (GitHub #4059): armis
    # classifies first, then a strong-identified netbox record claims the same
    # IP with the same hostname. A hostname is not identity
    # (stop-name-as-identity-evidence), so the netbox record does not adopt the
    # armis row: it is written as its own device, the address is decided as if
    # the names differed (a declarative inventory does not displace a live
    # holder), and the pair goes to review.
    ip = "192.0.2.86"
    hostname = "converge-type.example.com"
    netbox_id = "netbox:source-a:device:netbox-converge-#{System.unique_integer([:positive])}"

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => hostname,
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => "armis-converge-#{System.unique_integer([:positive])}",
                     "integration_type" => "armis",
                     "armis_type" => "Tablet"
                   }
                 }
               ],
               actor: actor
             )

    holder = fetch_device_by_ip!(actor, ip)
    assert holder.type == "Tablet"

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => hostname,
                   "source" => "netbox",
                   "metadata" => %{
                     "integration_id" => netbox_id,
                     "integration_type" => "netbox",
                     "netbox_device_type" => "Switch"
                   }
                 }
               ],
               actor: actor
             )

    holder_now = fetch_device_by_ip!(actor, ip)
    assert holder_now.uid == holder.uid
    assert holder_now.type == "Tablet"
    refute "netbox" in holder_now.discovery_sources

    assert %{rows: [[netbox_uid]]} =
             Repo.query!(
               "SELECT device_id FROM platform.device_identifiers WHERE identifier_type = 'integration_id' AND identifier_value = $1",
               [netbox_id]
             )

    refute netbox_uid == holder.uid

    assert {:ok, %Device{deleted_at: nil} = netbox_device} =
             Device.get_by_uid(netbox_uid, false, actor: actor)

    assert netbox_device.type == "Switch"
    evidence = assert_hostname_pair_recorded(netbox_uid, holder.uid, ip, actor)

    assert evidence == %{
             "hostname" => hostname,
             "incoming_device_uid" => netbox_uid,
             "existing_device_uid" => holder.uid,
             "ip" => ip
           }
  end

  test "an existing IP-less integration duplicate is not merged on hostname agreement", %{
    actor: actor
  } do
    # Hostname and address are evidence, never identity (#4671): a device that
    # already exists is never merged into the address holder because their
    # hostnames agree. The pair is recorded for an operator instead.
    ip = "192.0.2.81"
    hostname = "merge-switch.example.com"

    integration_id =
      "netbox:source-a:device:synthetic-netbox-#{System.unique_integer([:positive])}"

    holder_update = %{
      "ip" => ip,
      "hostname" => hostname,
      "source" => "armis",
      "metadata" => %{"armis_type" => "Tablet"}
    }

    duplicate_update = %{
      "ip" => "192.0.2.85",
      "hostname" => hostname,
      "source" => "netbox",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "netbox",
        "netbox_device_type" => "Switch",
        "synthetic_history" => "retained"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([holder_update], actor: actor)
    holder = fetch_device_by_ip!(actor, ip)
    assert :ok = SyncIngestor.ingest_updates([duplicate_update], actor: actor)

    assert %{rows: [[duplicate_uid]]} =
             Repo.query!(
               "SELECT device_id FROM platform.device_identifiers WHERE identifier_type = 'integration_id' AND identifier_value = $1",
               [integration_id]
             )

    refute duplicate_uid == holder.uid

    # A previously persisted duplicate whose address was cleared.
    assert %{num_rows: 1} =
             Repo.query!("UPDATE platform.ocsf_devices SET ip = NULL WHERE uid = $1", [
               duplicate_uid
             ])

    followup =
      duplicate_update
      |> Map.put("ip", ip)
      |> Map.update!("metadata", &Map.delete(&1, "synthetic_history"))

    assert :ok = SyncIngestor.ingest_updates([followup], actor: actor)
    assert :ok = SyncIngestor.ingest_updates([followup], actor: actor)

    # Two devices: the holder keeps the address and its own classification, the
    # duplicate stays live and keeps its identifier and history.
    holder_now = fetch_device_by_ip!(actor, ip)
    assert holder_now.uid == holder.uid
    assert holder_now.type == "Tablet"
    refute "netbox" in holder_now.discovery_sources

    assert {:ok, %Device{deleted_at: nil} = duplicate} =
             Device.get_by_uid(duplicate_uid, false, actor: actor)

    assert duplicate.type == "Switch"
    assert duplicate.metadata["synthetic_history"] == "retained"

    assert %{rows: [[2]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.ocsf_devices WHERE hostname = $1 AND deleted_at IS NULL",
               [hostname]
             )

    assert %{rows: [[^duplicate_uid]]} =
             Repo.query!(
               "SELECT device_id FROM platform.device_identifiers WHERE identifier_type = 'integration_id' AND identifier_value = $1",
               [integration_id]
             )

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM platform.merge_audit WHERE from_device_id = $1 OR to_device_id = $1",
               [duplicate_uid]
             )

    assert_hostname_pair_recorded(duplicate_uid, holder.uid, ip, actor)
  end

  test "an untyped manual duplicate is not merged on hostname agreement and stays reclassifiable",
       %{actor: actor} do
    # The duplicate already exists, so hostname agreement does not merge it into
    # the address holder (#4671); the integration keeps reclassifying the
    # duplicate itself, and the pair is recorded for an operator.
    ip = "192.0.2.83"
    hostname = "untyped-merge.example.com"

    integration_id =
      "netbox:source-a:device:synthetic-untyped-#{System.unique_integer([:positive])}"

    duplicate = %{
      "hostname" => hostname,
      "source" => "manual",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "netbox",
        "type" => "Unknown"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([duplicate], actor: actor)

    assert %{rows: [[duplicate_uid]]} =
             Repo.query!(
               "SELECT device_id FROM platform.device_identifiers WHERE identifier_type = 'integration_id' AND identifier_value = $1",
               [integration_id]
             )

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => hostname,
                   "source" => "armis",
                   "metadata" => %{"armis_type" => "Tablet"}
                 }
               ],
               actor: actor
             )

    holder = fetch_device_by_ip!(actor, ip)
    refute holder.uid == duplicate_uid
    assert holder.type == "Tablet"

    followup = %{
      "ip" => ip,
      "hostname" => hostname,
      "source" => "netbox",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "netbox",
        "netbox_device_type" => "Switch"
      }
    }

    for type <- ["Switch", "Router", "Switch"] do
      update = put_in(followup, ["metadata", "netbox_device_type"], type)
      assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

      holder_now = fetch_device_by_ip!(actor, ip)
      assert holder_now.uid == holder.uid
      assert holder_now.type == "Tablet"

      assert {:ok, %Device{deleted_at: nil} = duplicate} =
               Device.get_by_uid(duplicate_uid, false, actor: actor)

      assert duplicate.type == type
      assert duplicate.type_id == if(type == "Switch", do: 10, else: 12)
      assert "manual" in duplicate.discovery_sources
      assert "netbox" in duplicate.discovery_sources
      assert duplicate.metadata["type_manually_set"] == false
    end

    assert_hostname_pair_recorded(duplicate_uid, holder.uid, ip, actor)

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => hostname,
                   "source" => "manual",
                   "metadata" => %{"type" => "Firewall"}
                 }
               ],
               actor: actor
             )

    assert :ok = SyncIngestor.ingest_updates([followup], actor: actor)
    manually_typed = fetch_device_by_ip!(actor, ip)
    assert manually_typed.type == "Firewall"
    assert manually_typed.type_id == 9
    assert manually_typed.metadata["type_manually_set"] == true
  end

  test "snapshot identity claims prevent adopting an unrelated holder", %{actor: actor} do
    ip = "192.0.2.82"
    hostname = "guard-switch.example.com"

    integration_id =
      "netbox:source-a:device:synthetic-snapshot-#{System.unique_integer([:positive])}"

    existing_update = %{
      "ip" => "192.0.2.84",
      "hostname" => "other-switch.example.com",
      "mac" => "00:00:5e:00:53:81",
      "source" => "netbox",
      "metadata" => %{
        "integration_id" => integration_id,
        "integration_type" => "netbox",
        "plugin_inventory_snapshot" => true,
        "netbox_device_type" => "Switch"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([existing_update], actor: actor)

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => hostname,
                   "source" => "armis",
                   "metadata" => %{"armis_type" => "Tablet"}
                 }
               ],
               actor: actor
             )

    holder = fetch_device_by_ip!(actor, ip)

    snapshot =
      existing_update
      |> Map.put("ip", ip)
      |> Map.put("hostname", hostname)
      |> Map.put("mac", "00:00:5e:00:53:82")

    assert :ok = SyncIngestor.ingest_updates([snapshot], actor: actor)
    unchanged = fetch_device_by_ip!(actor, ip)
    assert unchanged.uid == holder.uid
    assert unchanged.type == "Tablet"
    refute "netbox" in unchanged.discovery_sources

    assert %{rows: [[nil]]} =
             Repo.query!(
               "SELECT ip FROM platform.ocsf_devices WHERE mac = $1 AND deleted_at IS NULL",
               ["00:00:5e:00:53:82"]
             )
  end

  test "a later strong integration still forks when hostnames disagree", %{actor: actor} do
    # The arrival order of the test above with different hostnames: the
    # strong-identity fork rule decides alone, exactly as it does when the
    # hostnames agree, and the two identities stay distinct devices.
    ip = unique_ip()

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "holder-#{System.unique_integer([:positive])}",
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => "armis-diverge-#{System.unique_integer([:positive])}",
                     "integration_type" => "armis",
                     "armis_type" => "Tablet"
                   }
                 }
               ],
               actor: actor
             )

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "claimer-#{System.unique_integer([:positive])}",
                   "source" => "netbox",
                   "metadata" => %{
                     "integration_id" =>
                       "netbox:source-a:device:netbox-diverge-#{System.unique_integer([:positive])}",
                     "integration_type" => "netbox",
                     "netbox_device_type" => "Switch"
                   }
                 }
               ],
               actor: actor
             )

    holder = fetch_device_by_ip!(actor, ip)
    assert holder.type == "Tablet"
    assert "armis" in holder.discovery_sources
    refute "netbox" in holder.discovery_sources
  end

  test "an integration still fills a blank type on a manually created device", %{actor: actor} do
    ip = unique_ip()

    # Manual origin, but no type was ever chosen. There is no human answer to
    # protect here, so the integration's guess is strictly better than nothing.
    assert :ok =
             SyncIngestor.ingest_updates(
               [%{"ip" => ip, "hostname" => "blank-type-test", "source" => "manual"}],
               actor: actor
             )

    seeded = fetch_device_by_ip!(actor, ip)
    assert seeded.type in [nil, "", "Unknown"]

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "blank-type-test",
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => "armis-blank-#{System.unique_integer([:positive])}",
                     "integration_type" => "armis",
                     "armis_type" => "Tablet"
                   }
                 }
               ],
               actor: actor
             )

    assert fetch_device_by_ip!(actor, ip).type == "Tablet"
  end

  test "a manual placeholder type of Unknown is still upgraded by an integration", %{actor: actor} do
    ip = unique_ip()

    # "Unknown" is the absence of an answer, not an answer. Both Enrichment and
    # SRQL already treat it as the no-type sentinel, so there is nothing here
    # worth protecting from a better guess.
    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "unknown-type-test",
                   "source" => "manual",
                   "type" => "Unknown"
                 }
               ],
               actor: actor
             )

    assert :ok =
             SyncIngestor.ingest_updates(
               [
                 %{
                   "ip" => ip,
                   "hostname" => "unknown-type-test",
                   "source" => "armis",
                   "metadata" => %{
                     "integration_id" => "armis-unknown-#{System.unique_integer([:positive])}",
                     "integration_type" => "armis",
                     "armis_type" => "Tablet"
                   }
                 }
               ],
               actor: actor
             )

    assert fetch_device_by_ip!(actor, ip).type == "Tablet"
  end

  test "does not re-enable devices manually marked unmanaged", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "user-unmanaged-test",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => "armis-user-unmanaged-#{System.unique_integer([:positive])}",
        "integration_type" => "armis"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.is_managed == true

    assert {:ok, _updated} =
             device
             |> Ash.Changeset.for_update(:update, %{is_managed: false}, actor: actor)
             |> Ash.update(authorize?: false)

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    assert fetch_device_by_ip!(actor, ip).is_managed == false
  end

  test "does not reactivate devices manually marked inactive", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "user-inactive-test",
      "source" => "armis",
      "metadata" => %{
        "integration_id" => "armis-user-inactive-#{System.unique_integer([:positive])}",
        "integration_type" => "armis"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.is_managed == true
    assert device.is_active == true

    assert {:ok, _updated} = Device.mark_inactive(device, actor: actor)

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    updated = fetch_device_by_ip!(actor, ip)
    assert updated.is_managed == true
    assert updated.is_active == false
  end

  test "merges metadata maps across updates instead of replacing existing keys", %{actor: actor} do
    ip = unique_ip()

    initial = %{
      "ip" => ip,
      "hostname" => "metadata-merge-test",
      "source" => "mapper",
      "metadata" => %{
        "device_role" => "router",
        "sys_object_id" => ".1.3.6.1.4.1.41112"
      }
    }

    followup = %{
      "ip" => ip,
      "hostname" => "metadata-merge-test",
      "source" => "mapper",
      "metadata" => %{
        "sys_descr" => "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([initial], actor: actor)
    assert :ok = SyncIngestor.ingest_updates([followup], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.metadata["device_role"] == "router"
    assert device.metadata["sys_object_id"] == ".1.3.6.1.4.1.41112"
    assert device.metadata["sys_descr"] == "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"
  end

  test "maps sys_contact into owner while retaining sys_descr metadata", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "owner-test",
      "source" => "mapper",
      "metadata" => %{
        "sys_descr" => "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324",
        "sys_contact" => "Network Operations"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.owner == %{"name" => "Network Operations"}
    assert device.metadata["sys_descr"] == "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"
    assert device.metadata["sys_contact"] == "Network Operations"
  end

  test "falls back to router type from ip_forwarding when no enrichment rule matches", %{
    actor: actor
  } do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "edge01",
      "source" => "mapper",
      "metadata" => %{
        "sys_descr" => "Linux custom network appliance 1.0",
        "sys_name" => "edge01",
        "ip_forwarding" => "1"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.type == "Router"
    assert device.type_id == 12
  end

  test "falls back vendor from sys_object_id prefix when no enrichment rule matches", %{
    actor: actor
  } do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "switch-edge",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.9.1.1208",
        "sys_descr" => "Network appliance OS",
        "sys_name" => "edge-sw01",
        "ip_forwarding" => "2"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "Cisco"
  end

  test "classifies vJunos router as Juniper without falling through to MikroTik", %{
    actor: actor
  } do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "vjunos-lab-01",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.2636.1.1.1.2.160",
        "sys_descr" => "Juniper Networks, Inc. vJunos-router",
        "sys_name" => "vjunos-lab-01",
        "ip_forwarding" => "1"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "Juniper"
    assert device.type == "Router"
    assert device.type_id == 12
    refute device.vendor_name == "MikroTik"
    assert device.metadata["classification_rule_id"] == "juniper-router-vjunos"
  end

  test "replaces stale classification metadata when the same device is reclassified", %{
    actor: actor
  } do
    ip = unique_ip()

    mikrotik_update = %{
      "ip" => ip,
      "hostname" => "mikrotik-lab-01",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.14988.1",
        "sys_descr" => "MikroTik RouterOS RB5009UG+S+",
        "sys_name" => "mikrotik-lab-01",
        "ip_forwarding" => "1"
      }
    }

    juniper_update = %{
      "ip" => ip,
      "hostname" => "vjunos-lab-01",
      "source" => "mapper",
      "metadata" => %{
        "sys_object_id" => ".1.3.6.1.4.1.2636.1.1.1.2.160",
        "sys_descr" => "Juniper Networks, Inc. vJunos-router",
        "sys_name" => "vjunos-lab-01",
        "ip_forwarding" => "1"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([mikrotik_update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "MikroTik"
    assert device.metadata["classification_rule_id"] == "mikrotik-router"

    assert :ok = SyncIngestor.ingest_updates([juniper_update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "Juniper"
    assert device.metadata["classification_rule_id"] == "juniper-router-vjunos"
    refute device.metadata["classification_rule_id"] == "mikrotik-router"
  end

  test "maps RouterOS metadata into canonical os and hardware info", %{actor: actor} do
    ip = unique_ip()

    update = %{
      "ip" => ip,
      "hostname" => "mikrotik-rb5009",
      "source" => "mapper",
      "metadata" => %{
        "vendor_name" => "MikroTik",
        "model" => "RB5009UG+S+",
        "routeros_version" => "7.15.3",
        "architecture_name" => "arm64",
        "serial_number" => "ABC123XYZ",
        "sys_object_id" => ".1.3.6.1.4.1.14988.1",
        "sys_descr" => "MikroTik RouterOS RB5009UG+S+",
        "ip_forwarding" => "1"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.vendor_name == "MikroTik"
    assert device.model == "RB5009UG+S+"
    assert device.type == "Router"
    assert device.type_id == 12
    assert device.os == %{"name" => "RouterOS", "version" => "7.15.3"}
    assert device.hw_info == %{"cpu_architecture" => "arm64", "serial_number" => "ABC123XYZ"}
  end

  test "enriches existing device matched by IP with RouterOS metadata", %{actor: actor} do
    ip = unique_ip()
    existing_uid = "sr:" <> Ecto.UUID.generate()

    {:ok, _existing} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: existing_uid,
        ip: ip,
        hostname: "placeholder-router",
        metadata: %{
          "identity_state" => "provisional",
          "identity_source" => "mapper_ip_seed"
        }
      })
      |> Ash.create(actor: actor)

    update = %{
      "ip" => ip,
      "hostname" => "placeholder-router",
      "source" => "mapper",
      "metadata" => %{
        "vendor_name" => "MikroTik",
        "model" => "CHR",
        "routeros_version" => "7.16beta2",
        "architecture_name" => "x86_64",
        "serial_number" => "CHR-DEMO-001",
        "sys_descr" => "MikroTik RouterOS CHR",
        "ip_forwarding" => "1"
      }
    }

    assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

    device = fetch_device_by_ip!(actor, ip)
    assert device.uid == existing_uid
    assert device.vendor_name == "MikroTik"
    assert device.model == "CHR"
    assert device.os == %{"name" => "RouterOS", "version" => "7.16beta2"}
    assert device.hw_info == %{"cpu_architecture" => "x86_64", "serial_number" => "CHR-DEMO-001"}
    assert device.metadata["identity_state"] == "provisional"
  end

  test "an Armis write at a held IP takes it without remapping to the holder", %{actor: actor} do
    ip = unique_ip()
    existing_uid = "sr:existing-ip-#{System.unique_integer([:positive])}"

    {:ok, _existing} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: existing_uid,
        ip: ip,
        hostname: "existing-host",
        is_available: true,
        last_seen_time: DateTime.shift(DateTime.utc_now(), hour: -1)
      })
      |> Ash.create(actor: actor)

    update = %{
      "ip" => ip,
      "hostname" => "updated-host",
      "source" => "armis",
      "metadata" => %{
        "armis_device_id" => "armis-#{System.unique_integer([:positive])}",
        "integration_type" => "armis",
        "sys_descr" => "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"
      }
    }

    log =
      capture_log(fn ->
        assert :ok = SyncIngestor.ingest_updates([update], actor: actor)
      end)

    # The update carries a strong identifier, so it must NOT be remapped onto
    # whichever device happens to hold the IP (that adoption collapsed
    # distinct devices). Armis observed the device at this address, so the
    # address follows it (#4639): the holder releases it and stays live.
    {:ok, existing_device} = Device.get_by_uid(existing_uid, false, actor: actor)
    assert existing_device.hostname == "existing-host"
    assert existing_device.ip in [nil, ""]
    assert is_nil(existing_device.deleted_at)

    # (conflict recovery may or may not be exercised depending on lookup
    # timing; the behavioral assertions below are what matter)
    _ = log

    {:ok, devices} =
      Device
      |> Ash.Query.filter(hostname == "updated-host" and is_nil(deleted_at))
      |> Ash.read(actor: actor)
      |> Page.unwrap()

    assert [new_device | _] = Enum.filter(devices, &(&1.uid != existing_uid))
    assert new_device.ip == ip
    assert fetch_device_by_ip!(actor, ip).uid == new_device.uid
    assert new_device.metadata["sys_descr"] == "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324"
  end

  test "refreshes inventory rollups after sync ingest", %{actor: actor} do
    unique = System.unique_integer([:positive])
    vendor = "Vendor-#{unique}"
    type = "Type-#{unique}"
    available_ip = unique_ip()
    unavailable_ip = unique_ip()

    Repo.query!("SELECT platform.refresh_device_inventory_rollups()")

    baseline_total = inventory_count!("total")
    baseline_available = inventory_count!("available")
    baseline_unavailable = inventory_count!("unavailable")
    baseline_unknown = inventory_count!("unknown")
    baseline_type = type_count!(type)
    baseline_vendor = vendor_count!(vendor)

    available_update = %{
      "ip" => available_ip,
      "hostname" => "rollup-available-#{unique}",
      "source" => "mapper",
      "is_available" => true,
      "metadata" => %{
        "vendor_name" => vendor,
        "type" => type
      }
    }

    unavailable_update = %{
      "ip" => unavailable_ip,
      "hostname" => "rollup-unavailable-#{unique}",
      "source" => "mapper",
      "is_available" => false,
      "metadata" => %{
        "vendor_name" => vendor,
        "type" => type
      }
    }

    assert :ok = SyncIngestor.ingest_updates([available_update, unavailable_update], actor: actor)

    assert inventory_count!("total") == baseline_total + 2
    # The mapper's sighting is evidence that a device is up; its `false` is no evidence,
    # so that device is counted unknown by merged availability, not unavailable.
    assert inventory_count!("available") == baseline_available + 1
    assert inventory_count!("unavailable") == baseline_unavailable
    assert inventory_count!("unknown") == baseline_unknown + 1
    assert type_count!(type) == baseline_type + 2
    assert vendor_count!(vendor) == baseline_vendor + 2
  end

  # fix-device-attribute-source-precedence: name / hostname, vendor / model, type /
  # type_id / device_role, integration_type and owned metadata keys are ranked by the
  # source and evidence strength recorded with them, not last-writer-wins. Every write
  # here targets one existing device by device_id, as a source with a resolved
  # identity does, so only the ranking is under test.
  describe "ranked device attributes" do
    setup %{actor: actor} do
      seed_oui!(%{0x1CB3C9 => "Example NIC Vendor", 0x24A43C => "Example Radio Co"})
      {:ok, actor: actor}
    end

    test "a hostname-less census sighting keeps the SNMP sysName, in any batch composition",
         %{actor: actor} do
      for batches <- [
            [[:mapper], [:census]],
            [[:mapper, :census]],
            [[:census, :mapper]]
          ] do
        device = new_device!(actor)

        updates = %{
          mapper: source_update(device, "mapper", hostname: "ap-01"),
          census: census_update(device)
        }

        ingest_batches!(actor, batches, updates)

        assert %{name: "ap-01", hostname: "ap-01"} = stored(device),
               "batches: #{inspect(batches)}"
      end
    end

    test "a hypervisor node's name settles on the platform inventory name", %{actor: actor} do
      orders = [
        [[:awx], [:hypervisor_without_name]],
        [[:awx], [:mapper], [:hypervisor], [:awx], [:mapper]],
        [[:hypervisor, :mapper, :awx]],
        [[:awx, :mapper, :hypervisor]]
      ]

      for batches <- orders do
        device = new_device!(actor)

        updates = %{
          awx: source_update(device, "awx", hostname: "hv-node-01", metadata: awx_metadata()),
          mapper: source_update(device, "mapper", hostname: "pve-a"),
          hypervisor:
            source_update(device, "hypervisor_enrichment",
              hostname: "pve-node-a",
              metadata: hypervisor_metadata()
            ),
          hypervisor_without_name:
            source_update(device, "hypervisor_enrichment", metadata: hypervisor_metadata())
        }

        ingest_batches!(actor, batches, updates)

        expected = if :hypervisor in List.flatten(batches), do: "pve-node-a", else: "hv-node-01"

        assert %{name: ^expected, hostname: ^expected} = stored(device),
               "batches: #{inspect(batches)}"
      end
    end

    test "vendor evidence is ranked: agent software < OUI registrant < hardware vendor", %{
      actor: actor
    } do
      hardware_snmp = %{"sys_object_id" => ".1.3.6.1.4.1.41112.1.6", "sys_descr" => "UAP"}
      net_snmp = %{"sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10", "sys_descr" => "Linux 6.1"}

      net_snmp_on_juniper = %{
        "sys_object_id" => ".1.3.6.1.4.1.8072.3.2.10",
        "sys_descr" => "Juniper Networks vSRX"
      }

      cases = [
        {"a sysObjectID hardware vendor survives an OUI registrant spelling it differently",
         [{"mapper", mac: :oui_mac, metadata: hardware_snmp}, {:census, mac: :oui_mac}],
         "Ubiquiti"},
        {"a sysDescr hardware vendor survives an OUI update",
         [
           {"mapper", mac: :oui_mac, metadata: %{"sys_descr" => "Cisco IOS Software"}},
           {:census, mac: :oui_mac}
         ], "Cisco"},
        {"an OUI vendor survives a sysObjectID naming agent software",
         [{:census, mac: :oui_mac}, {"mapper", metadata: net_snmp}], "Example NIC Vendor"},
        {"a sysDescr hardware vendor under the agent-software enterprise replaces the OUI",
         [{:census, mac: :oui_mac}, {"mapper", metadata: net_snmp_on_juniper}], "Juniper"},
        {"an OUI vendor replaces the same source's OUI vendor",
         [{:census, mac: :oui_mac}, {:census, mac: :other_oui_mac}], "Example Radio Co"},
        {"a metadata agent-software vendor leaves the OUI vendor",
         [{:census, mac: :oui_mac}, {"armis", metadata: %{"vendor" => "Net-SNMP"}}],
         "Example NIC Vendor"},
        {"a metadata hardware vendor replaces the OUI vendor",
         [{:census, mac: :oui_mac}, {"armis", metadata: %{"vendor" => "Example Switch Co"}}],
         "Example Switch Co"},
        {"an automation inventory's own platform name is not a vendor",
         [
           {:census, mac: :oui_mac},
           {"awx", metadata: Map.put(awx_metadata(), "vendor", "Ansible")}
         ], "Example NIC Vendor"}
      ]

      for {description, writes, expected} <- cases do
        device = new_device!(actor)
        macs = %{oui_mac: oui_mac("1C:B3:C9"), other_oui_mac: oui_mac("24:A4:3C")}

        Enum.each(writes, fn {source, opts} ->
          opts = Keyword.update(opts, :mac, nil, &Map.fetch!(macs, &1))

          case source do
            :census -> ingest!(actor, [census_update(device, opts)])
            source -> ingest!(actor, [source_update(device, source, opts)])
          end
        end)

        assert %{vendor_name: ^expected} = stored(device), description
      end
    end

    test "a scrubbed identity is empty, not a recorded clear: the next sysName and OUI refill it",
         %{actor: actor} do
      device = new_device!(actor)
      hardware_snmp = %{"sys_object_id" => ".1.3.6.1.4.1.41112.1.6", "sys_descr" => "UAP"}

      ingest!(actor, [
        source_update(device, "hypervisor_enrichment",
          hostname: "pve-node-a",
          metadata: hypervisor_metadata()
        )
      ])

      ingest!(actor, [source_update(device, "mapper", hostname: "pve-a", metadata: hardware_snmp)])

      assert %{name: "pve-node-a", vendor_name: "Ubiquiti"} = stored(device)

      assert {:ok, live} = Device.get_by_uid(device.uid, false, actor: actor)
      assert {:ok, _} = Device.soft_delete(live, "stale", "system:ranked_test", actor: actor)

      assert {%{errors: 0}, _} =
               DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [
                 %{uid: device.uid}
               ])

      assert %{name: nil, hostname: nil, vendor_name: nil} = stored(device)

      assert %Ash.BulkResult{status: :success} =
               Device
               |> Ash.Query.for_read(:read, %{include_deleted: true})
               |> Ash.Query.filter(uid == ^device.uid)
               |> Ash.bulk_update(:restore, %{}, actor: actor, return_errors?: true)

      ingest!(actor, [source_update(device, "mapper", hostname: "sw-02")])
      ingest!(actor, [census_update(device, mac: oui_mac("1C:B3:C9"))])

      assert %{name: "sw-02", hostname: "sw-02", vendor_name: "Example NIC Vendor"} =
               stored(device)
    end

    test "a platform product name writes neither vendor nor model", %{actor: actor} do
      device = new_device!(actor)

      ingest!(actor, [
        source_update(device, "mapper",
          metadata: %{"sys_descr" => "Example Board X1, Juniper Networks", "model" => "X1"}
        )
      ])

      ingest!(actor, [
        source_update(device, "proxmox",
          metadata: %{
            "integration_type" => "proxmox",
            "vendor_name" => "Proxmox",
            "model" => "PVE"
          }
        )
      ])

      assert %{vendor_name: "Juniper", model: "X1"} = stored(device)
    end

    test "a sysDescr naming only an operating system writes no model and no vendor tier", %{
      actor: actor
    } do
      os_only = %{"sys_descr" => "Linux custom network appliance 1.0"}
      unvendored = new_device!(actor)
      oui_first = new_device!(actor)

      ingest!(actor, [source_update(unvendored, "mapper", metadata: os_only)])
      assert %{vendor_name: nil, model: nil} = stored(unvendored)

      ingest!(actor, [census_update(unvendored, mac: oui_mac("1C:B3:C9"))])
      assert %{vendor_name: "Example NIC Vendor", model: nil} = stored(unvendored)

      ingest!(actor, [census_update(oui_first, mac: oui_mac("1C:B3:C9"))])

      ingest!(actor, [
        source_update(oui_first, "mapper", mac: oui_mac("1C:B3:C9"), metadata: os_only)
      ])

      assert %{vendor_name: "Example NIC Vendor", model: nil} = stored(oui_first)
    end

    test "an operating system classification is not a vendor and does not suppress the OUI", %{
      actor: actor
    } do
      with_rule_file!("""
      rules:
        - id: test-os-as-vendor
          enabled: true
          priority: 900
          confidence: 65
          reason: "An override that names an operating system as the vendor"
          match:
            any:
              metadata.passive_fingerprint.tcp.os_family: ["linux"]
          set:
            vendor_name: "Linux"
            type: "Server"
            type_id: 1
            os_family: "Linux"
      """)

      fingerprint = %{"passive_fingerprint.tcp.os_family" => "linux"}
      vendored = new_device!(actor)
      empty = new_device!(actor)

      ingest!(actor, [census_update(vendored, mac: oui_mac("1C:B3:C9"))])

      ingest!(actor, [
        source_update(vendored, "passive-netprobe", metadata: fingerprint),
        source_update(empty, "passive-netprobe", mac: oui_mac("24:A4:3C"), metadata: fingerprint)
      ])

      assert %{vendor_name: "Example NIC Vendor", model: nil} = stored(vendored)
      assert %{vendor_name: "Example Radio Co", os_family: "Linux"} = stored(empty)
    end

    test "type and integration type are ranked, and a role-only write keeps the type", %{
      actor: actor
    } do
      hypervisor = new_device!(actor)
      routed = new_device!(actor)

      ingest!(actor, [
        source_update(hypervisor, "hypervisor_enrichment", metadata: hypervisor_metadata())
      ])

      ingest!(actor, [source_update(hypervisor, "awx", metadata: awx_metadata())])
      ingest!(actor, [source_update(hypervisor, "mapper", metadata: %{"ip_forwarding" => "1"})])
      MapperResultsIngestor.persist_role_metadata([role_update(hypervisor, "host")], actor)

      assert %{
               type: "Hypervisor",
               type_id: 99,
               device_role: "hypervisor",
               integration_type: "hypervisor"
             } = stored(hypervisor)

      assert [%{"target_kind" => "pve_host"}] =
               PluginInputPayloadBuilder.normalize_rows("devices", [device_row(hypervisor)])

      ingest!(actor, [source_update(routed, "mapper", metadata: %{"ip_forwarding" => "1"})])
      MapperResultsIngestor.persist_role_metadata([role_update(routed, "switch_l2")], actor)

      assert %{type: "Router", type_id: 12, device_role: "switch_l2"} = stored(routed)
    end

    test "alternating inventory writes leave a node's plugin input item unchanged", %{
      actor: actor
    } do
      device = new_device!(actor)

      hypervisor =
        source_update(device, "hypervisor_enrichment",
          hostname: "pve-node-a",
          metadata:
            Map.put(
              hypervisor_metadata(),
              "integration_id",
              "proxmox:v3:source-a:node:pve-node-a"
            )
        )

      awx =
        source_update(device, "awx",
          hostname: "hv-node-01",
          metadata: Map.put(awx_metadata(), "integration_id", "awx:host:hv-node-01")
        )

      ingest!(actor, [hypervisor])
      ingest!(actor, [awx])
      [after_awx] = PluginInputPayloadBuilder.normalize_rows("devices", [device_row(device)])
      ingest!(actor, [hypervisor])

      [after_hypervisor] =
        PluginInputPayloadBuilder.normalize_rows("devices", [device_row(device)])

      assert after_awx == after_hypervisor

      assert %{"provider_ref" => "proxmox:node:pve-node-a", "target_kind" => "pve_host"} =
               after_hypervisor

      refute Map.has_key?(after_hypervisor, "integration_id")
    end

    test "an owned metadata key is replaced only by its owner", %{actor: actor} do
      owned = new_device!(actor)
      absent = new_device!(actor)

      ingest!(actor, [
        source_update(owned, "hypervisor_enrichment",
          metadata: Map.put(hypervisor_metadata(), "proxmox_node", "pve-a")
        )
      ])

      for device <- [owned, absent] do
        ingest!(actor, [
          source_update(device, "awx", metadata: Map.put(awx_metadata(), "proxmox_node", "pve-b"))
        ])
      end

      assert stored(owned).proxmox_node == "pve-a"
      assert stored(absent).proxmox_node == "pve-b"
    end
  end

  describe "RDNS provenance and IP-literal name repair" do
    test "RDNS stamps name provenance and survives subsequent fallback syncs", %{actor: actor} do
      device = new_device!(actor)
      ingest!(actor, [census_update(device)])
      assert %{name: ip, hostname: nil} = stored(device)
      assert ip == device.ip

      {:ok, loaded} = Device.get_by_uid(device.uid, false, actor: actor)
      now = ~U[2026-08-14 12:00:00Z]

      assert {:ok, %{looked_up: 1, updated: 1, skipped: 0, errors: 0}} =
               DeviceHostnameRdns.run(
                 %{batch_size: 10, timeout_ms: 250, overwrite_existing: false},
                 devices: [loaded],
                 actor: actor,
                 now: now,
                 cache?: false,
                 lookup: fn _ip, _opts -> {"rdns-edge.example.com", "ok", nil} end
               )

      assert %{name: "rdns-edge.example.com", hostname: "rdns-edge.example.com"} = stored(device)
      assert name_provenance(device) == %{"source" => "rdns", "strength" => 2}

      ingest!(actor, [source_update(device, "sweep"), census_update(device)])
      assert %{name: "rdns-edge.example.com", hostname: "rdns-edge.example.com"} = stored(device)
    end

    test "RDNS returns :skipped when stronger or peer strength-2 provenance rejects overwrite", %{
      actor: actor
    } do
      snmp_device = new_device!(actor)
      observed_device = new_device!(actor)

      ingest!(actor, [source_update(snmp_device, "mapper", hostname: "snmp-sw.example.com")])
      ingest!(actor, [source_update(observed_device, "sweep", hostname: "sweep-sw.example.com")])

      {:ok, loaded_snmp} = Device.get_by_uid(snmp_device.uid, false, actor: actor)
      {:ok, loaded_observed} = Device.get_by_uid(observed_device.uid, false, actor: actor)
      now = ~U[2026-08-14 12:30:00Z]

      assert {:ok, %{looked_up: 2, updated: 0, skipped: 2, errors: 0}} =
               DeviceHostnameRdns.run(
                 %{batch_size: 10, timeout_ms: 250, overwrite_existing: true},
                 devices: [loaded_snmp, loaded_observed],
                 actor: actor,
                 now: now,
                 cache?: false,
                 lookup: fn _ip, _opts -> {"rdns-override.example.com", "ok", nil} end
               )

      assert %{name: "snmp-sw.example.com", hostname: "snmp-sw.example.com"} = stored(snmp_device)

      assert %{name: "sweep-sw.example.com", hostname: "sweep-sw.example.com"} =
               stored(observed_device)

      assert rdns_looked_up_at_meta(snmp_device) == DateTime.to_iso8601(now)
      assert rdns_looked_up_at_meta(observed_device) == DateTime.to_iso8601(now)
    end

    test "follow_kept_address_names tracks kept IP without promoting hostname and leaves tombstones and real names",
         %{actor: actor} do
      uniq = System.unique_integer([:positive, :monotonic])
      old_v6_tagged = "2001:db8:2::#{Integer.to_string(rem(uniq, 60_000) + 1, 16)}"
      old_v6_untagged = "2001:db8:2::#{Integer.to_string(rem(uniq + 1, 60_000) + 1, 16)}"
      new_v4_tagged = unique_ip()
      new_v4_untagged = unique_ip()

      split_tagged = new_device!(actor)
      split_untagged = new_device!(actor)
      deleted_split = new_device!(actor)
      pre_provenance_named = new_device!(actor)

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET ip = $2, name = $2, hostname = 'split-tagged.example.com',
            attribute_provenance = '{"name":{"source":"sweep","strength":1}}'::jsonb
        WHERE uid = $1
        """,
        [split_tagged.uid, old_v6_tagged]
      )

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET ip = $2, name = $2, hostname = 'split-untagged.example.com',
            attribute_provenance = '{}'::jsonb
        WHERE uid = $1
        """,
        [split_untagged.uid, old_v6_untagged]
      )

      deleted_ip = deleted_split.ip

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET name = '192.0.2.99', hostname = 'deleted-split.example.com',
            attribute_provenance = '{}'::jsonb,
            deleted_at = now(), deleted_reason = 'merged', deleted_by = 'test'
        WHERE uid = $1
        """,
        [deleted_split.uid]
      )

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET name = 'Custom Core', hostname = NULL, attribute_provenance = '{}'::jsonb
        WHERE uid = $1
        """,
        [pre_provenance_named.uid]
      )

      ingest!(actor, [
        census_update(%{split_tagged | ip: new_v4_tagged}),
        census_update(%{split_untagged | ip: new_v4_untagged}),
        census_update(pre_provenance_named)
      ])

      now = ~U[2026-08-14 12:00:00Z]

      deleted_records =
        DeviceRecords.build_device_upsert_records(
          [
            {Normalize.normalize_update(%{
               "device_id" => deleted_split.uid,
               "ip" => deleted_ip,
               "source" => "sweep"
             }), deleted_split.uid}
          ],
          now
        )

      assert {:ok, _} = DeviceWrites.bulk_upsert_devices(deleted_records)

      assert %{ip: ^new_v4_tagged, name: ^new_v4_tagged, hostname: "split-tagged.example.com"} =
               stored(split_tagged)

      assert name_provenance(split_tagged) == %{"source" => "sweep", "strength" => 1}

      assert %{
               ip: ^new_v4_untagged,
               name: ^new_v4_untagged,
               hostname: "split-untagged.example.com"
             } = stored(split_untagged)

      assert name_provenance(split_untagged) == nil
      assert %{name: "192.0.2.99", hostname: "deleted-split.example.com"} = stored(deleted_split)
      assert %{name: "Custom Core", hostname: nil} = stored(pre_provenance_named)
    end

    test "follow_kept_address_names updates untagged IP-literal name on re-IP and clears link-local",
         %{actor: actor} do
      uniq = System.unique_integer([:positive, :monotonic])
      old_v6 = "2001:db8:1::#{Integer.to_string(rem(uniq, 60_000) + 1, 16)}"
      new_v4 = unique_ip()
      link_local = "fe80::#{Integer.to_string(rem(uniq + 1, 60_000) + 1, 16)}"

      reip_device = new_device!(actor)
      link_local_device = new_device!(actor)

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET ip = $2, name = $2, hostname = NULL, attribute_provenance = '{}'::jsonb
        WHERE uid = $1
        """,
        [reip_device.uid, old_v6]
      )

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET ip = $2, name = '192.0.2.91', hostname = NULL,
            attribute_provenance = '{"name":{"source":"sweep","strength":1}}'::jsonb
        WHERE uid = $1
        """,
        [link_local_device.uid, link_local]
      )

      ingest!(actor, [census_update(%{reip_device | ip: new_v4})])
      assert %{ip: ^new_v4, name: ^new_v4} = stored(reip_device)

      ingest!(actor, [census_update(%{link_local_device | ip: link_local})])

      assert %{ip: ^link_local, name: nil} = stored(link_local_device)
      assert name_provenance(link_local_device) == nil
    end

    test "RDNS run skips soft-deleted tombstones and leaves them untouched", %{actor: actor} do
      device = new_device!(actor)
      {:ok, live} = Device.get_by_uid(device.uid, false, actor: actor)
      {:ok, _deleted} = Device.soft_delete(live, "stale", "test", actor: actor)
      {:ok, tombstone} = Device.get_by_uid(device.uid, true, actor: actor)

      assert {:ok, %{looked_up: 1, updated: 0, skipped: 1, errors: 0}} =
               DeviceHostnameRdns.run(
                 %{batch_size: 10, timeout_ms: 250, overwrite_existing: true},
                 devices: [tombstone],
                 actor: actor,
                 now: ~U[2026-08-14 13:00:00Z],
                 cache?: false,
                 lookup: fn _ip, _opts -> {"tombstone.example.com", "ok", nil} end
               )

      assert %{name: nil, hostname: nil} = stored(device)
      assert name_provenance(device) == nil
      assert rdns_looked_up_at_meta(device) == nil
    end

    test "follow_kept_address_names handles IPv6 zone-IDs and CIDR names", %{actor: actor} do
      uniq = System.unique_integer([:positive, :monotonic])
      hex = Integer.to_string(rem(uniq, 60_000) + 100, 16)
      zone_ip = "fe80::#{hex}%eth0"
      zone_name_v4 = unique_ip()
      cidr_name_v4 = unique_ip()

      zone_name_device = new_device!(actor)
      cidr_name_device = new_device!(actor)
      zone_ip_device = new_device!(actor)

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET name = 'fe80::1%eth0', hostname = NULL, attribute_provenance = '{}'::jsonb
        WHERE uid = $1
        """,
        [zone_name_device.uid]
      )

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET name = '2001:db8::99/64', hostname = NULL, attribute_provenance = '{}'::jsonb
        WHERE uid = $1
        """,
        [cidr_name_device.uid]
      )

      Repo.query!(
        """
        UPDATE platform.ocsf_devices
        SET ip = $2, name = '192.0.2.92/24', hostname = NULL, attribute_provenance = '{}'::jsonb
        WHERE uid = $1
        """,
        [zone_ip_device.uid, zone_ip]
      )

      ingest!(actor, [
        census_update(%{zone_name_device | ip: zone_name_v4}),
        census_update(%{cidr_name_device | ip: cidr_name_v4}),
        census_update(%{zone_ip_device | ip: zone_ip})
      ])

      assert %{ip: ^zone_name_v4, name: ^zone_name_v4} = stored(zone_name_device)
      assert %{ip: ^cidr_name_v4, name: ^cidr_name_v4, hostname: nil} = stored(cidr_name_device)
      assert name_provenance(cidr_name_device) == nil
      assert %{ip: ^zone_ip, name: nil} = stored(zone_ip_device)
      assert name_provenance(zone_ip_device) == nil
    end
  end

  describe "the attribute strength decision" do
    # platform.sr_attribute_write_accepted/4 decides in the upsert and the ranked
    # writes; AttributeStrength.accepted?/4 decides in-batch. They must agree.
    test "the SQL decision and its Elixir mirror agree" do
      tag = fn source, strength -> %{"group" => %{"source" => source, "strength" => strength}} end

      cases = [
        # {stored, incoming, stored_populated?, accepted?}
        {%{}, tag.("census", 1), false, true},
        {%{}, tag.("census", 1), true, false},
        {%{}, tag.("awx", 3), true, true},
        {tag.("mapper", 4), tag.("census", 1), true, false},
        {tag.("mapper", 4), tag.("hypervisor", 5), true, true},
        {tag.("mapper", 4), tag.("mapper", 4), true, true},
        {tag.("camera", 4), tag.("mapper", 4), true, false},
        {tag.("camera", 2), tag.("mapper", 1), false, false},
        {tag.("camera", 2), %{}, false, false}
      ]

      for {stored, incoming, populated?, expected} <- cases do
        assert AttributeStrength.accepted?(stored, incoming, "group", populated?) == expected

        assert %{rows: [[^expected]]} =
                 Repo.query!(
                   "SELECT platform.sr_attribute_write_accepted($1::jsonb, $2::jsonb, 'group', $3)",
                   [stored, incoming, populated?]
                 )
      end
    end
  end

  describe "captured Ubiquiti payload fixtures" do
    test "router fixture classifies as Ubiquiti Router", %{actor: actor} do
      ip = unique_ip()
      update = load_fixture_update!("ubiquiti_router_update.json", ip)

      assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

      device = fetch_device_by_ip!(actor, ip)
      assert device.vendor_name == "Ubiquiti"
      assert device.type == "Router"
      assert device.type_id == 12
      assert String.starts_with?(device.model, "UDM-Pro")
    end

    test "switch fixture classifies as Ubiquiti Switch", %{actor: actor} do
      ip = unique_ip()
      update = load_fixture_update!("ubiquiti_switch_update.json", ip)

      assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

      device = fetch_device_by_ip!(actor, ip)
      assert device.vendor_name == "Ubiquiti"
      assert device.type == "Switch"
      assert device.type_id == 10
      assert device.model == "USW-Pro-24"
    end

    test "access-point fixture classifies as Ubiquiti Access Point", %{actor: actor} do
      ip = unique_ip()
      update = load_fixture_update!("ubiquiti_ap_update.json", ip)

      assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

      device = fetch_device_by_ip!(actor, ip)
      assert device.vendor_name == "Ubiquiti"
      assert device.type == "Access Point"
      assert device.type_id == 99
      assert device.model == "U6-LR"
    end
  end

  describe "captured Aruba payload fixture" do
    test "aruba fixture does not match Ubiquiti and classifies as Aruba Switch", %{actor: actor} do
      ip = unique_ip()
      update = load_fixture_update!("aruba_switch_update.json", ip)

      assert :ok = SyncIngestor.ingest_updates([update], actor: actor)

      device = fetch_device_by_ip!(actor, ip)
      assert device.vendor_name == "Aruba"
      assert device.type == "Switch"
      assert device.type_id == 10
      assert device.metadata["classification_rule_id"] == "aruba-switch"
    end
  end

  # The hostname-agreement pair was recorded as a decision and opened a
  # de-duplication task for an operator. Returns the decision's evidence.
  defp assert_hostname_pair_recorded(uid_a, uid_b, ip, actor) do
    pair = Enum.sort([uid_a, uid_b])
    {:ok, decisions} = IdentityDecision.for_device(uid_a, actor: actor)

    assert [decision | _] =
             Enum.filter(
               decisions,
               &(&1.decision_kind == :policy_block and
                   &1.reason == "hostname_agreement_not_identity" and
                   &1.device_uids == pair and &1.subject == ip)
             ),
           "the hostname-agreement pair was not recorded as a decision"

    {:ok, tasks} = DeduplicationTask.for_device(uid_a, actor: actor)

    assert Enum.any?(tasks, &(&1.device_uids == pair and &1.status == :open)),
           "no open de-duplication task for the pair"

    decision.evidence
  end

  defp new_device!(actor) do
    uid = "sr:" <> Ecto.UUID.generate()
    ip = unique_ip()

    assert {:ok, device} =
             Device
             |> Ash.Changeset.for_create(:create, %{uid: uid, ip: ip, partition: "default"})
             |> Ash.create(actor: actor)

    device
  end

  defp source_update(device, source, opts \\ []) do
    %{
      "device_id" => device.uid,
      "ip" => device.ip,
      "partition" => "default",
      "source" => source,
      "metadata" => Keyword.get(opts, :metadata, %{})
    }
    |> put_present("hostname", Keyword.get(opts, :hostname))
    |> put_present("mac", Keyword.get(opts, :mac))
  end

  # The passive census sends the address and MAC of a binding, never a hostname.
  defp census_update(device, opts \\ []) do
    mac = Keyword.get(opts, :mac)

    device
    |> source_update("netprobe-census", mac: mac)
    |> Map.put("metadata", if(mac, do: %{"mac" => mac}, else: %{}))
  end

  # A unique MAC under a seeded OUI prefix, so no two devices share one.
  defp oui_mac(prefix) do
    suffix =
      [:positive, :monotonic]
      |> System.unique_integer()
      |> rem(0xFFFFFF)
      |> Integer.to_string(16)
      |> String.pad_leading(6, "0")

    suffix
    |> String.graphemes()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &Enum.join/1)
    |> then(&"#{prefix}:#{&1}")
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp awx_metadata do
    %{"integration_type" => "awx", "type" => "host", "device_role" => "ansible_host"}
  end

  defp hypervisor_metadata do
    %{
      "integration_type" => "hypervisor",
      "device_role" => "hypervisor",
      "hypervisor_provider_ref" => "proxmox:node:pve-node-a"
    }
  end

  defp role_update(device, role) do
    %{
      device_id: device.uid,
      role: %{role: role, confidence: 0.9, source: "mapper_role_heuristic_v1"}
    }
  end

  defp ingest!(actor, updates),
    do: assert(:ok = SyncIngestor.ingest_updates(updates, actor: actor))

  defp ingest_batches!(actor, batches, updates) do
    Enum.each(batches, fn batch -> ingest!(actor, Enum.map(batch, &Map.fetch!(updates, &1))) end)
  end

  defp stored(device) do
    %{rows: [row]} =
      Repo.query!(
        """
        SELECT ip, name, hostname, vendor_name, model, type, type_id,
               metadata->>'device_role', metadata->>'integration_type',
               metadata->>'proxmox_node', os->>'family'
        FROM platform.ocsf_devices WHERE uid = $1
        """,
        [device.uid]
      )

    [:ip, :name, :hostname, :vendor_name, :model, :type, :type_id, :device_role]
    |> Kernel.++([:integration_type, :proxmox_node, :os_family])
    |> Enum.zip(row)
    |> Map.new()
  end

  defp name_provenance(device) do
    %{rows: [[tag]]} =
      Repo.query!(
        "SELECT attribute_provenance->'name' FROM platform.ocsf_devices WHERE uid = $1",
        [device.uid]
      )

    tag
  end

  defp rdns_looked_up_at_meta(device) do
    %{rows: [[looked_up_at]]} =
      Repo.query!(
        "SELECT metadata#>>'{rdns,looked_up_at}' FROM platform.ocsf_devices WHERE uid = $1",
        [device.uid]
      )

    looked_up_at
  end

  defp device_row(device) do
    %{columns: columns, rows: [row]} =
      Repo.query!(
        """
        SELECT uid, ip, hostname, name, vendor_name, model, tags, metadata
        FROM platform.ocsf_devices WHERE uid = $1
        """,
        [device.uid]
      )

    columns |> Enum.zip(row) |> Map.new()
  end

  # Registers OUI prefixes in the active dataset snapshot (inside the test's
  # sandbox transaction), creating the snapshot when none is active.
  defp seed_oui!(prefixes) do
    snapshot_id =
      case Repo.query!(
             "SELECT id FROM platform.netflow_oui_dataset_snapshots WHERE is_active LIMIT 1"
           ) do
        %{rows: [[id]]} ->
          id

        %{rows: []} ->
          %{rows: [[id]]} =
            Repo.query!("""
            INSERT INTO platform.netflow_oui_dataset_snapshots (id, source_url, fetched_at, is_active)
            VALUES (gen_random_uuid(), 'https://oui.example.invalid/oui.csv', now(), true)
            RETURNING id
            """)

          id
      end

    Enum.each(prefixes, fn {prefix, organization} ->
      Repo.query!(
        """
        INSERT INTO platform.netflow_oui_prefixes (snapshot_id, oui_prefix_int, oui_prefix_hex, organization)
        VALUES ($1, $2, $3, $4)
        ON CONFLICT (snapshot_id, oui_prefix_int) DO UPDATE SET organization = EXCLUDED.organization
        """,
        [
          snapshot_id,
          prefix,
          prefix |> Integer.to_string(16) |> String.pad_leading(6, "0"),
          organization
        ]
      )
    end)
  end

  defp with_rule_file!(yaml) do
    dir = Application.fetch_env!(:serviceradar_core, :device_enrichment_rules_dir)
    path = Path.join(dir, "ranked-attributes-#{System.unique_integer([:positive])}.yaml")
    File.write!(path, yaml)
    DeviceEnrichmentRules.reload()

    on_exit(fn ->
      File.rm(path)
      DeviceEnrichmentRules.reload()
    end)
  end

  defp fetch_device_by_ip!(actor, ip) do
    query = Ash.Query.filter(Device, ip == ^ip)
    assert {:ok, result} = Ash.read(query, actor: actor)

    devices =
      case result do
        %Ash.Page.Keyset{results: rows} -> rows
        rows when is_list(rows) -> rows
      end

    assert devices != []

    device =
      Enum.max_by(devices, fn row ->
        {
          row.modified_time || ~U[1970-01-01 00:00:00Z],
          row.created_time || ~U[1970-01-01 00:00:00Z],
          row.uid
        }
      end)

    device
  end

  defp unique_ip do
    fn -> System.unique_integer([:positive, :monotonic]) end
    |> Stream.repeatedly()
    |> Enum.find_value(fn n ->
      octet2 = rem(div(n, 65_025), 250) + 1
      octet3 = rem(div(n, 255), 250) + 1
      octet4 = rem(n, 250) + 1
      ip = "10.#{octet2}.#{octet3}.#{octet4}"

      case Repo.query("SELECT 1 FROM platform.ocsf_devices WHERE ip = $1 LIMIT 1", [ip]) do
        {:ok, %{rows: []}} -> ip
        _ -> nil
      end
    end)
  end

  defp unique_seeded_ip(seed) do
    <<octet2, octet3, octet4, _rest::binary>> = :crypto.hash(:sha256, seed)
    "10.#{1 + rem(octet2, 250)}.#{1 + rem(octet3, 250)}.#{1 + rem(octet4, 250)}"
  end

  defp unique_mac do
    suffix =
      [:positive]
      |> System.unique_integer()
      |> Integer.to_string(16)
      |> String.pad_leading(10, "0")

    suffix
    |> String.upcase()
    |> String.graphemes()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &Enum.join/1)
    |> then(&"02:#{&1}")
  end

  defp load_fixture_update!(file_name, ip) do
    fixture_path =
      Path.join([
        __DIR__,
        "..",
        "..",
        "support",
        "fixtures",
        "snmp",
        file_name
      ])

    fixture_path
    |> File.read!()
    |> Jason.decode!()
    |> Map.put("ip", ip)
  end

  defp inventory_count!(key) do
    case Repo.query("SELECT value FROM platform.device_inventory_counts WHERE key = $1", [key]) do
      {:ok, %{rows: [[value]]}} when is_integer(value) -> value
      {:ok, %{rows: []}} -> 0
    end
  end

  defp type_count!(type) do
    case Repo.query("SELECT count FROM platform.device_inventory_type_counts WHERE type = $1", [
           type
         ]) do
      {:ok, %{rows: [[value]]}} when is_integer(value) -> value
      {:ok, %{rows: []}} -> 0
    end
  end

  defp vendor_count!(vendor) do
    case Repo.query(
           "SELECT count FROM platform.device_inventory_vendor_counts WHERE vendor_name = $1",
           [vendor]
         ) do
      {:ok, %{rows: [[value]]}} when is_integer(value) -> value
      {:ok, %{rows: []}} -> 0
    end
  end

  defp ensure_inventory_rollup_schema! do
    Repo.query!("""
    CREATE TABLE IF NOT EXISTS platform.device_inventory_counts (
      key text PRIMARY KEY,
      value bigint NOT NULL DEFAULT 0,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS platform.device_inventory_type_counts (
      type text PRIMARY KEY,
      count bigint NOT NULL DEFAULT 0,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE TABLE IF NOT EXISTS platform.device_inventory_vendor_counts (
      vendor_name text PRIMARY KEY,
      count bigint NOT NULL DEFAULT 0,
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    Repo.query!("""
    CREATE OR REPLACE FUNCTION platform.refresh_device_inventory_rollups()
    RETURNS void
    LANGUAGE plpgsql
    AS $$
    BEGIN
      TRUNCATE TABLE platform.device_inventory_counts;
      TRUNCATE TABLE platform.device_inventory_type_counts;
      TRUNCATE TABLE platform.device_inventory_vendor_counts;

      INSERT INTO platform.device_inventory_counts (key, value, updated_at)
      SELECT 'total', COUNT(*)::bigint, now()
      FROM platform.ocsf_devices
      WHERE deleted_at IS NULL;

      INSERT INTO platform.device_inventory_counts (key, value, updated_at)
      SELECT 'available', COUNT(*)::bigint, now()
      FROM platform.ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_available, false) = true;

      INSERT INTO platform.device_inventory_counts (key, value, updated_at)
      SELECT 'unavailable', COUNT(*)::bigint, now()
      FROM platform.ocsf_devices
      WHERE deleted_at IS NULL
        AND COALESCE(is_available, false) = false;

      INSERT INTO platform.device_inventory_type_counts (type, count, updated_at)
      SELECT COALESCE(NULLIF(trim(type), ''), 'Unknown') AS type,
             COUNT(*)::bigint AS count,
             now()
      FROM platform.ocsf_devices
      WHERE deleted_at IS NULL
      GROUP BY COALESCE(NULLIF(trim(type), ''), 'Unknown');

      INSERT INTO platform.device_inventory_vendor_counts (vendor_name, count, updated_at)
      SELECT COALESCE(NULLIF(trim(vendor_name), ''), 'Unknown') AS vendor_name,
             COUNT(*)::bigint AS count,
             now()
      FROM platform.ocsf_devices
      WHERE deleted_at IS NULL
      GROUP BY COALESCE(NULLIF(trim(vendor_name), ''), 'Unknown');
    END;
    $$;
    """)
  end

  defp restore_env_snapshot(key, {:ok, value}),
    do: Application.put_env(:serviceradar_core, key, value)

  defp restore_env_snapshot(key, :error), do: Application.delete_env(:serviceradar_core, key)
end
