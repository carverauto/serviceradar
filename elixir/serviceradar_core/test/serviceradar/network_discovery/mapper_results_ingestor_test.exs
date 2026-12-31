defmodule ServiceRadar.NetworkDiscovery.MapperResultsIngestorTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias Ecto.Adapters.Postgres
  alias Ecto.Query.Planner
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.Repo

  test "guest ports keep the SNMP media type without claiming a physical link" do
    for {name, kind} <- [
          {"tap831i2", "virtual"},
          {"veth832i13", "virtual"},
          {"taproom", "physical"},
          {"port-r", "physical"}
        ] do
      row =
        MapperResultsIngestor.normalize_interface(%{
          device_id: "synthetic-host",
          if_index: 15,
          if_type: 6,
          if_name: name
        })

      assert row.if_type == 6
      assert row.if_type_name == "ethernetCsmacd"
      assert row.interface_kind == kind
    end
  end

  describe "normalize_interface/1 with available_metrics" do
    test "normalizes available_metrics from string-keyed map" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "available_metrics" => [
          %{
            "name" => "ifInOctets",
            "oid" => ".1.3.6.1.2.1.2.2.1.10",
            "data_type" => "counter",
            "supports_64bit" => true,
            "oid_64bit" => ".1.3.6.1.2.1.31.1.1.1.6",
            "category" => "traffic",
            "unit" => "bytes"
          },
          %{
            "name" => "ifOutOctets",
            "oid" => ".1.3.6.1.2.1.2.2.1.16",
            "data_type" => "counter",
            "supports_64bit" => true,
            "oid_64bit" => ".1.3.6.1.2.1.31.1.1.1.10",
            "category" => "traffic",
            "unit" => "bytes"
          }
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics
      assert length(result.available_metrics) == 2

      [first, second] = result.available_metrics

      assert first["name"] == "ifInOctets"
      assert first["oid"] == ".1.3.6.1.2.1.2.2.1.10"
      assert first["data_type"] == "counter"
      assert first["supports_64bit"] == true
      assert first["oid_64bit"] == ".1.3.6.1.2.1.31.1.1.1.6"
      assert first["category"] == "traffic"
      assert first["unit"] == "bytes"

      assert second["name"] == "ifOutOctets"
      assert second["category"] == "traffic"
    end

    test "normalizes available_metrics from atom-keyed map" do
      update = %{
        device_id: "device-001",
        device_ip: "192.168.1.1",
        if_index: 1,
        if_name: "eth0",
        available_metrics: [
          %{
            name: "ifInErrors",
            oid: ".1.3.6.1.2.1.2.2.1.14",
            data_type: "counter",
            supports_64bit: false,
            oid_64bit: "",
            category: "errors",
            unit: "errors"
          }
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics
      assert length(result.available_metrics) == 1

      [metric] = result.available_metrics

      assert metric["name"] == "ifInErrors"
      assert metric["oid"] == ".1.3.6.1.2.1.2.2.1.14"
      assert metric["data_type"] == "counter"
      assert metric["supports_64bit"] == false
      assert metric["category"] == "errors"
      assert metric["unit"] == "errors"
    end

    test "returns nil available_metrics for empty list" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "available_metrics" => []
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics == nil
    end

    test "returns nil available_metrics for missing field" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0"
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics == nil
    end

    test "returns nil available_metrics for invalid value (not a list)" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "available_metrics" => "invalid"
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics == nil
    end

    test "handles metrics with all categories" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "available_metrics" => [
          %{"name" => "ifInOctets", "category" => "traffic", "unit" => "bytes"},
          %{"name" => "ifInErrors", "category" => "errors", "unit" => "errors"},
          %{"name" => "ifInUcastPkts", "category" => "packets", "unit" => "packets"},
          %{"name" => "temperature", "category" => "environmental", "unit" => "celsius"},
          %{"name" => "powerStatus", "category" => "status", "unit" => "boolean"}
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics
      assert length(result.available_metrics) == 5

      categories = Enum.map(result.available_metrics, & &1["category"])
      assert "traffic" in categories
      assert "errors" in categories
      assert "packets" in categories
      assert "environmental" in categories
      assert "status" in categories
    end

    test "handles supports_64bit as string" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "available_metrics" => [
          %{"name" => "ifInOctets", "supports_64bit" => "true"},
          %{"name" => "ifInErrors", "supports_64bit" => "false"}
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics
      [first, second] = result.available_metrics

      assert first["supports_64bit"] == true
      assert second["supports_64bit"] == false
    end

    test "handles mixed key formats in metric maps" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "available_metrics" => [
          %{
            "name" => "ifInOctets",
            :oid => ".1.3.6.1.2.1.2.2.1.10",
            "DataType" => "counter",
            :category => "traffic"
          }
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.available_metrics
      [metric] = result.available_metrics

      # The normalize_metric function should handle the various key formats
      assert metric["name"] == "ifInOctets"
      assert metric["oid"] == ".1.3.6.1.2.1.2.2.1.10"
      assert metric["category"] == "traffic"
    end

    test "decodes available_metrics elements that arrive as JSON strings" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 3,
        "if_name" => "eth0",
        "available_metrics" => [
          Jason.encode!(%{
            "name" => "ifInOctets",
            "oid" => ".1.3.6.1.2.1.2.2.1.10",
            "data_type" => "counter",
            "supports_64bit" => true,
            "oid_64bit" => ".1.3.6.1.2.1.31.1.1.1.6"
          }),
          # Mixed with a regular map to confirm both shapes normalize.
          %{
            "name" => "ifOutOctets",
            "oid" => ".1.3.6.1.2.1.2.2.1.16",
            "supports_64bit" => false
          },
          # Non-JSON garbage should be dropped, not persisted as nil.
          "not-json"
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert [first, second] = result.available_metrics

      # The JSON-string element is decoded into a proper map and the 64-bit
      # capability is preserved instead of being dropped.
      assert first["name"] == "ifInOctets"
      assert first["supports_64bit"] == true
      assert first["oid_64bit"] == ".1.3.6.1.2.1.31.1.1.1.6"

      assert second["name"] == "ifOutOctets"
      assert second["supports_64bit"] == false
    end

    test "preserves all interface fields alongside available_metrics" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "if_descr" => "Ethernet Interface 0",
        "if_type" => 6,
        "if_speed" => 1_000_000_000,
        "if_admin_status" => 1,
        "if_oper_status" => 1,
        "available_metrics" => [
          %{
            "name" => "ifInOctets",
            "oid" => ".1.3.6.1.2.1.2.2.1.10",
            "data_type" => "counter",
            "supports_64bit" => true,
            "oid_64bit" => ".1.3.6.1.2.1.31.1.1.1.6",
            "category" => "traffic",
            "unit" => "bytes"
          }
        ]
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.device_id == "device-001"
      assert result.device_ip == "192.168.1.1"
      assert result.if_index == 1
      assert result.if_name == "eth0"
      assert result.if_descr == "Ethernet Interface 0"
      assert result.if_type == 6
      assert result.if_speed == 1_000_000_000
      assert result.if_admin_status == 1
      assert result.if_oper_status == 1
      assert result.available_metrics
      assert length(result.available_metrics) == 1
    end

    test "strips unifi controller metadata for non-unifi interface rows" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "1",
        "source" => "snmp",
        "metadata" => %{
          "source" => "snmp",
          "discovery_id" => "abc",
          "unifi_api_urls" => "https://192.168.10.1/proxy/network/integration/v1",
          "unifi_api_names" => "tonka01",
          "controller_name" => "tonka01"
        }
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result
      assert result.metadata["source"] == "snmp"
      assert result.metadata["discovery_id"] == "abc"
      refute Map.has_key?(result.metadata, "unifi_api_urls")
      refute Map.has_key?(result.metadata, "unifi_api_names")
      refute Map.has_key?(result.metadata, "controller_name")
    end

    test "keeps unifi metadata for unifi interface rows" do
      update = %{
        "device_id" => "device-001",
        "device_ip" => "192.168.1.1",
        "if_index" => 1,
        "if_name" => "eth0",
        "source" => "unifi-api",
        "metadata" => %{
          "source" => "unifi-api",
          "unifi_api_urls" => "https://192.168.2.1/proxy/network/integration/v1"
        }
      }

      result = MapperResultsIngestor.normalize_interface(update)

      assert result

      assert result.metadata["unifi_api_urls"] ==
               "https://192.168.2.1/proxy/network/integration/v1"
    end
  end

  describe "normalize_topology/1 confidence scoring" do
    test "assigns high confidence to LLDP links" do
      result =
        MapperResultsIngestor.normalize_topology(%{
          "protocol" => "LLDP",
          "local_device_ip" => "192.168.1.1",
          "neighbor_port_id" => "Gi1/0/1",
          "neighbor_mgmt_addr" => "192.168.1.2",
          "neighbor_system_name" => "switch-01",
          "metadata" => %{}
        })

      assert result.metadata["confidence_tier"] == "high"
      assert result.metadata["confidence_score"] == 95
      assert result.metadata["confidence_reason"] == "direct_lldp_neighbor"
    end

    test "assigns medium confidence to unifi-api bridge/uplink links" do
      result =
        MapperResultsIngestor.normalize_topology(%{
          "protocol" => "UniFi-API",
          "local_device_ip" => "192.168.1.130",
          "neighbor_port_id" => "eth0",
          "neighbor_chassis_id" => "aa:bb:cc:dd:ee:ff",
          "neighbor_mgmt_addr" => "192.168.1.131",
          "metadata" => %{"source" => "unifi-api"}
        })

      assert result.metadata["confidence_tier"] == "medium"
      assert result.metadata["confidence_score"] == 78
      assert result.metadata["confidence_reason"] == "bridge_uplink_with_neighbor_ip"
    end

    test "assigns low confidence when evidence is insufficient" do
      result =
        MapperResultsIngestor.normalize_topology(%{
          "protocol" => "unknown",
          "local_device_ip" => "192.168.1.130",
          "metadata" => %{}
        })

      assert result.metadata["confidence_tier"] == "low"
      assert result.metadata["confidence_score"] == 20
      assert result.metadata["confidence_reason"] == "insufficient_neighbor_evidence"
    end

    test "hydrates topology neighbor fields from neighbor_identity payload" do
      result =
        MapperResultsIngestor.normalize_topology(%{
          "protocol" => "LLDP",
          "local_device_ip" => "192.168.1.195",
          "local_device_id" => "sr:uswpro24-a",
          "neighbor_identity" => %{
            "management_ip" => "192.168.1.87",
            "device_id" => "sr:usw-aggregation",
            "chassis_id" => "aa:bb:cc:dd:ee:ff",
            "port_id" => "Gi1/0/48",
            "port_descr" => "uplink",
            "system_name" => "USWAggregation"
          },
          "metadata" => %{}
        })

      assert result.neighbor_mgmt_addr == "192.168.1.87"
      assert result.neighbor_device_id == "sr:usw-aggregation"
      assert result.neighbor_chassis_id == "aa:bb:cc:dd:ee:ff"
      assert result.neighbor_port_id == "Gi1/0/48"
      assert result.neighbor_port_descr == "uplink"
      assert result.neighbor_system_name == "USWAggregation"
      assert result.metadata["neighbor_identity"]["management_ip"] == "192.168.1.87"
    end

    test "hydrates topology from observation v2 envelope and preserves source endpoint uids" do
      result =
        MapperResultsIngestor.normalize_topology(%{
          "metadata" => %{
            "source" => "snmp-arp-fdb",
            "observation_v2_json" =>
              Jason.encode!(%{
                "contract_version" => "mapper.topology_observation.v2",
                "source_protocol" => "snmp-l2",
                "source_adapter" => "snmp.v1",
                "evidence_class" => "inferred",
                "confidence_tier" => "medium",
                "source_endpoint" => %{
                  "uid" => "mac-f492bf75c721",
                  "device_id" => "mac-f492bf75c721",
                  "ip" => "152.117.116.178",
                  "if_name" => "eth0"
                },
                "target_endpoint" => %{
                  "uid" => "chassis-0cea1432d277",
                  "device_id" => "sr:tonka01",
                  "ip" => "192.168.10.1",
                  "mac" => "0c:ea:14:32:d2:77",
                  "port_id" => "eth4"
                }
              })
          }
        })

      assert result.protocol == "snmp-l2"
      assert result.local_device_id == "mac-f492bf75c721"
      assert result.local_if_name == "eth0"
      assert result.neighbor_device_id == "sr:tonka01"
      assert result.neighbor_mgmt_addr == "192.168.10.1"
      assert result.neighbor_port_id == "eth4"
      assert result.metadata["observation_contract_version"] == "mapper.topology_observation.v2"
      assert result.metadata["observation_source_adapter"] == "snmp.v1"
      assert result.metadata["source_local_uid"] == "mac-f492bf75c721"
      assert result.metadata["source_target_uid"] == "chassis-0cea1432d277"
      assert result.metadata["confidence_tier"] == "medium"
      assert result.metadata["evidence_class"] == "inferred-segment"
    end

    test "provisional endpoint enrichment upgrades mapper relation defaults" do
      devices = %{"sr:peer" => %{metadata: %{"identity_state" => "provisional"}}}

      for {protocol, source, family} <- [
            {"LLDP", "lldp", "CONNECTS_TO"},
            {"CDP", "cdp", "CONNECTS_TO"},
            {"SNMP-L2", "snmp-arp-fdb", "INFERRED_TO"}
          ] do
        record =
          MapperResultsIngestor.normalize_topology(%{
            "protocol" => protocol,
            "neighbor_device_id" => "sr:peer",
            "metadata" => %{"source" => source, "relation_family" => family}
          })

        assert record.neighbor_device_id == "sr:peer"
        [link] = MapperResultsIngestor.enrich_resolved_topology_records([record], devices)
        assert link.metadata["relation_family"] == "ATTACHED_TO"
      end
    end

    test "preserves endpoint-attachment evidence for UniFi wireless client topology" do
      result =
        MapperResultsIngestor.normalize_topology(%{
          "protocol" => "UniFi-API",
          "local_device_ip" => "192.168.1.233",
          "local_if_index" => 0,
          "local_if_name" => "wireless",
          "neighbor_mgmt_addr" => "192.168.1.215",
          "metadata" => %{
            "source" => "unifi-api-wireless-client",
            "evidence_class" => "endpoint-attachment",
            "relation_type" => "ATTACHED_TO",
            "relation_family" => "ATTACHED_TO",
            "confidence_reason" => "controller_client_association"
          }
        })

      assert result.metadata["source"] == "unifi-api-wireless-client"
      assert result.metadata["evidence_class"] == "endpoint-attachment"
      assert result.metadata["relation_type"] == "ATTACHED_TO"
      assert result.metadata["relation_family"] == "ATTACHED_TO"
      assert result.metadata["confidence_reason"] == "controller_client_association"
    end
  end

  describe "prune_unattributed_unifi_links/1" do
    test "drops unattributed UniFi links when attributed SNMP-like evidence exists for same pair" do
      left = "sr:left-1"
      right = "sr:right-1"

      records = [
        %{
          protocol: "UniFi-API",
          local_device_id: left,
          local_device_ip: "192.168.1.10",
          local_if_index: 0,
          local_if_name: nil,
          neighbor_device_id: right,
          neighbor_mgmt_addr: "192.168.1.11"
        },
        %{
          protocol: "LLDP",
          local_device_id: left,
          local_device_ip: "192.168.1.10",
          local_if_index: 7,
          local_if_name: "eth7",
          neighbor_device_id: right,
          neighbor_mgmt_addr: "192.168.1.11"
        }
      ]

      pruned = MapperResultsIngestor.prune_unattributed_unifi_links(records)
      assert length(pruned) == 1
      assert hd(pruned).protocol == "LLDP"
    end

    test "keeps unattributed UniFi links when no attributed evidence exists for pair" do
      records = [
        %{
          protocol: "UniFi-API",
          local_device_id: "sr:left-2",
          local_device_ip: "192.168.1.20",
          local_if_index: 0,
          local_if_name: nil,
          neighbor_device_id: "sr:right-2",
          neighbor_mgmt_addr: "192.168.1.21"
        }
      ]

      assert MapperResultsIngestor.prune_unattributed_unifi_links(records) == records
    end
  end

  describe "infer_reverse_interface_hints/1" do
    test "infers local_if_name from reverse LLDP neighbor port id" do
      records = [
        %{
          protocol: "LLDP",
          local_device_id: "sr:uswpro24-a",
          neighbor_device_id: "sr:uswagg",
          local_if_index: 25,
          local_if_name: nil,
          neighbor_port_id: "50:6f:72:74:20:31",
          neighbor_port_descr: "SFP_ 1",
          metadata: %{"confidence_tier" => "high"}
        },
        %{
          protocol: "UniFi-API",
          local_device_id: "sr:uswagg",
          neighbor_device_id: "sr:uswpro24-a",
          local_if_index: 0,
          local_if_name: nil,
          neighbor_port_id: nil,
          neighbor_port_descr: nil,
          metadata: %{}
        }
      ]

      [_, reverse] = MapperResultsIngestor.infer_reverse_interface_hints(records)
      assert reverse.local_if_name == "port 1"
      assert reverse.metadata["local_if_name_inferred"] == "port 1"
    end

    test "does not override existing local interface attribution" do
      records = [
        %{
          protocol: "LLDP",
          local_device_id: "sr:a",
          neighbor_device_id: "sr:b",
          local_if_index: 12,
          local_if_name: nil,
          neighbor_port_id: "50:6f:72:74:20:32",
          neighbor_port_descr: "Port 2",
          metadata: %{"confidence_tier" => "high"}
        },
        %{
          protocol: "UniFi-API",
          local_device_id: "sr:b",
          neighbor_device_id: "sr:a",
          local_if_index: 8,
          local_if_name: "Port 8",
          neighbor_port_id: nil,
          neighbor_port_descr: nil,
          metadata: %{}
        }
      ]

      [_, reverse] = MapperResultsIngestor.infer_reverse_interface_hints(records)
      assert reverse.local_if_index == 8
      assert reverse.local_if_name == "Port 8"
      refute Map.has_key?(reverse.metadata, "local_if_name_inferred")
    end
  end

  describe "suppress_topology_sighting_candidate?/1" do
    test "suppresses low-confidence public SNMP ARP/FDB sightings without neighbor name" do
      record = %{
        protocol: "SNMP-L2",
        neighbor_mgmt_addr: "204.209.51.58",
        neighbor_system_name: nil,
        metadata: %{
          "source" => "snmp-arp-fdb",
          "confidence_reason" => "single_identifier_inference"
        }
      }

      assert MapperResultsIngestor.suppress_topology_sighting_candidate?(record)
    end

    test "suppresses low-confidence private SNMP ARP/FDB sightings without neighbor name" do
      record = %{
        protocol: "SNMP-L2",
        neighbor_mgmt_addr: "192.168.1.87",
        neighbor_system_name: nil,
        metadata: %{
          "source" => "snmp-arp-fdb",
          "confidence_reason" => "single_identifier_inference"
        }
      }

      assert MapperResultsIngestor.suppress_topology_sighting_candidate?(record)
    end

    test "does not suppress when neighbor system name is present" do
      record = %{
        protocol: "SNMP-L2",
        neighbor_mgmt_addr: "204.209.51.58",
        neighbor_system_name: "wan-uplink",
        metadata: %{
          "source" => "snmp-arp-fdb",
          "confidence_reason" => "single_identifier_inference"
        }
      }

      refute MapperResultsIngestor.suppress_topology_sighting_candidate?(record)
    end
  end

  describe "resolve_topology_records/2" do
    test "sanitize_topology_records/1 strips non-canonical endpoint ids before resolution" do
      records = [
        %{
          local_device_id: "nil",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: "default:192.168.10.154",
          neighbor_mgmt_addr: "192.168.10.154",
          metadata: %{}
        }
      ]

      [sanitized] = MapperResultsIngestor.sanitize_topology_records(records)

      assert sanitized.local_device_id == nil
      assert sanitized.neighbor_device_id == nil
      assert sanitized.metadata["source_local_uid"] == nil
      assert sanitized.metadata["source_target_uid"] == "default:192.168.10.154"
    end

    test "resolves local and neighbor by IP first and keeps unresolved neighbor" do
      records = [
        %{
          local_device_id: "default:192.168.1.1",
          local_device_ip: "192.168.1.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "192.168.1.87",
          neighbor_system_name: nil,
          neighbor_chassis_id: nil
        },
        %{
          local_device_id: "default:192.168.1.1",
          local_device_ip: "192.168.1.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "external-host",
          neighbor_chassis_id: nil
        }
      ]

      index = %{
        uid_to_uid: %{"sr:farm01" => "sr:farm01"},
        ip_to_uid: %{
          "192.168.1.1" => "sr:farm01",
          "192.168.1.87" => "sr:uswagg"
        },
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved, unresolved_neighbor] =
        MapperResultsIngestor.resolve_topology_records(records, index)

      assert resolved.local_device_id == "sr:farm01"
      assert resolved.neighbor_device_id == "sr:uswagg"
      assert resolved.metadata["source_local_uid"] == "default:192.168.1.1"
      assert resolved.metadata["source_target_uid"] == nil
      assert unresolved_neighbor.local_device_id == "sr:farm01"
      assert unresolved_neighbor.neighbor_device_id == nil
      assert unresolved_neighbor.metadata["source_local_uid"] == "default:192.168.1.1"
    end

    test "resolves neighbor from system name and chassis id when mgmt ip is missing" do
      records = [
        %{
          local_device_id: "sr:farm01",
          local_device_ip: "192.168.1.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "USWAggregation.local",
          neighbor_chassis_id: nil
        },
        %{
          local_device_id: "sr:farm01",
          local_device_ip: "192.168.1.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: nil,
          neighbor_chassis_id: "AA:BB:CC:DD:EE:FF"
        }
      ]

      index = %{
        uid_to_uid: %{"sr:farm01" => "sr:farm01", "sr:uswagg" => "sr:uswagg"},
        ip_to_uid: %{"192.168.1.1" => "sr:farm01"},
        name_to_uid: %{{"default", "uswaggregation"} => "sr:uswagg"},
        mac_to_uid: %{"AABBCCDDEEFF" => "sr:uswagg"}
      }

      [by_name, by_mac] = MapperResultsIngestor.resolve_topology_records(records, index)

      assert by_name.neighbor_device_id == "sr:uswagg"
      assert by_mac.neighbor_device_id == "sr:uswagg"
    end

    test "prefers chassis MAC over a conflicting neighbor IP" do
      # Farm Catalyst FDB can report vJunos' chassis MAC on the same port
      # whose ARP table still has a dead MikroTik's IP. IP-first resolution
      # glued those into one neighbor and later into one device.
      records = [
        %{
          local_device_id: "sr:farm01-switch",
          local_device_ip: "192.168.1.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "192.168.6.167",
          neighbor_system_name: nil,
          neighbor_chassis_id: "bc:24:11:26:40:e7",
          metadata: %{
            "source" => "snmp-arp-fdb",
            "confidence_reason" => "cross_subnet_arp_fdb_port_mapping"
          }
        }
      ]

      index = %{
        uid_to_uid: %{
          "sr:farm01-switch" => "sr:farm01-switch",
          "sr:vjuniper" => "sr:vjuniper",
          "sr:mikrotik" => "sr:mikrotik"
        },
        ip_to_uid: %{
          "192.168.1.1" => "sr:farm01-switch",
          "192.168.6.167" => "sr:mikrotik"
        },
        name_to_uid: %{},
        mac_to_uid: %{"BC24112640E7" => "sr:vjuniper"}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)

      assert resolved.local_device_id == "sr:farm01-switch"
      assert resolved.neighbor_device_id == "sr:vjuniper"
    end

    test "does not fall back to IP when a weak L2 sighting carries an unknown chassis MAC" do
      records = [
        %{
          local_device_id: "sr:farm01-switch",
          local_device_ip: "192.168.1.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "192.168.6.167",
          neighbor_system_name: nil,
          neighbor_chassis_id: "bc:24:11:26:40:e7",
          metadata: %{
            "source" => "snmp-arp-fdb",
            "confidence_reason" => "cross_subnet_arp_fdb_port_mapping"
          }
        }
      ]

      index = %{
        uid_to_uid: %{"sr:farm01-switch" => "sr:farm01-switch", "sr:mikrotik" => "sr:mikrotik"},
        ip_to_uid: %{
          "192.168.1.1" => "sr:farm01-switch",
          "192.168.6.167" => "sr:mikrotik"
        },
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)

      assert resolved.local_device_id == "sr:farm01-switch"
      assert resolved.neighbor_device_id == nil
    end

    test "LLDP still falls back to neighbor IP when the chassis MAC is unknown" do
      records = [
        %{
          local_device_id: "sr:core-1",
          local_device_ip: "10.99.0.11",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "10.99.0.12",
          neighbor_system_name: "CORE-2",
          neighbor_chassis_id: "aa:bb:cc:dd:ee:12",
          protocol: "LLDP",
          metadata: %{"source" => "lldp"}
        }
      ]

      index = %{
        uid_to_uid: %{"sr:core-1" => "sr:core-1", "sr:core-2" => "sr:core-2"},
        ip_to_uid: %{"10.99.0.11" => "sr:core-1", "10.99.0.12" => "sr:core-2"},
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)

      assert resolved.neighbor_device_id == "sr:core-2"
    end

    test "preserves records when local endpoint cannot be canonically resolved" do
      records = [
        %{
          local_device_id: "default:10.10.10.10",
          local_device_ip: "10.10.10.10",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "192.168.1.87",
          neighbor_system_name: "USWAggregation",
          neighbor_chassis_id: nil
        }
      ]

      index = %{
        uid_to_uid: %{},
        ip_to_uid: %{"192.168.1.87" => "sr:uswagg"},
        name_to_uid: %{{"default", "uswaggregation"} => "sr:uswagg"},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert is_binary(resolved.local_device_id)
      assert String.starts_with?(resolved.local_device_id, "sr:")
      assert resolved.neighbor_device_id == "sr:uswagg"
      assert resolved.metadata["source_local_uid"] == "default:10.10.10.10"
    end

    test "treats default-prefixed neighbor ids as unresolved when canonical device cannot be found" do
      records = [
        %{
          local_device_id: "sr:tonka01",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: "default:192.168.10.96",
          neighbor_mgmt_addr: "192.168.10.96",
          neighbor_system_name: nil,
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      index = %{
        uid_to_uid: %{"sr:tonka01" => "sr:tonka01"},
        ip_to_uid: %{"192.168.10.1" => "sr:tonka01"},
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert resolved.local_device_id == "sr:tonka01"
      assert resolved.neighbor_device_id == nil
      assert resolved.metadata["source_target_uid"] == "default:192.168.10.96"
    end

    test "treats sentinel neighbor ids as unresolved" do
      records = [
        %{
          local_device_id: "sr:tonka01",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: "nil",
          neighbor_mgmt_addr: nil,
          neighbor_system_name: nil,
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      index = %{
        uid_to_uid: %{"sr:tonka01" => "sr:tonka01"},
        ip_to_uid: %{"192.168.10.1" => "sr:tonka01"},
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert resolved.local_device_id == "sr:tonka01"
      assert resolved.neighbor_device_id == nil
      assert resolved.metadata["source_target_uid"] == nil
    end

    test "ignores non-canonical index mappings and falls back to canonical id generation" do
      records = [
        %{
          local_device_id: "nil",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "192.168.10.154",
          neighbor_system_name: nil,
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      index = %{
        uid_to_uid: %{"nil" => "nil"},
        ip_to_uid: %{"192.168.10.1" => "nil", "192.168.10.154" => "nil"},
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert is_binary(resolved.local_device_id)
      assert String.starts_with?(resolved.local_device_id, "sr:")
      assert resolved.local_device_id != "nil"
      assert resolved.neighbor_device_id == nil
      assert resolved.metadata["source_local_uid"] == nil
    end

    test "falls through poisoned uid mapping and still resolves by ip" do
      records = [
        %{
          local_device_id: "default:192.168.10.1",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "192.168.10.154",
          neighbor_system_name: nil,
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      index = %{
        uid_to_uid: %{"default:192.168.10.1" => "nil"},
        ip_to_uid: %{
          "192.168.10.1" => "sr:tonka01",
          "192.168.10.154" => "sr:aruba-10-154"
        },
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert resolved.local_device_id == "sr:tonka01"
      assert resolved.neighbor_device_id == "sr:aruba-10-154"
      assert resolved.metadata["source_local_uid"] == "default:192.168.10.1"
    end

    test "preserves canonical sr neighbor ids even when they are not indexed" do
      records = [
        %{
          local_device_id: "sr:tonka01",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: "sr:endpoint-10-96",
          neighbor_mgmt_addr: "192.168.10.96",
          neighbor_system_name: nil,
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      index = %{
        uid_to_uid: %{"sr:tonka01" => "sr:tonka01"},
        ip_to_uid: %{"192.168.10.1" => "sr:tonka01"},
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert resolved.local_device_id == "sr:tonka01"
      assert resolved.neighbor_device_id == "sr:endpoint-10-96"
    end

    test "preserves explicit canonical device ids ahead of conflicting ip matches" do
      records = [
        %{
          local_device_id: "sr:tonka01",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: "sr:aruba-10-154",
          neighbor_mgmt_addr: "192.168.10.154",
          neighbor_system_name: "aruba-24g-02",
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      index = %{
        uid_to_uid: %{},
        ip_to_uid: %{
          "192.168.10.1" => "sr:7fcc84b5-fb2f-4624-9451-23b00bbbe9ea",
          "192.168.10.154" => "sr:aruba-10-154"
        },
        name_to_uid: %{{"default", "aruba-24g-02"} => "sr:aruba-10-154"},
        mac_to_uid: %{}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert resolved.local_device_id == "sr:tonka01"
      assert resolved.neighbor_device_id == "sr:aruba-10-154"
    end

    test "reconciles previously unresolved endpoints after canonical identity becomes available" do
      records = [
        %{
          local_device_id: "sr:tonka01",
          local_device_ip: "192.168.10.1",
          neighbor_device_id: "default:192.168.10.154",
          neighbor_mgmt_addr: "192.168.10.154",
          neighbor_system_name: "aruba-24g-02",
          neighbor_chassis_id: nil,
          partition: "default"
        }
      ]

      unresolved_index = %{
        uid_to_uid: %{"sr:tonka01" => "sr:tonka01"},
        ip_to_uid: %{"192.168.10.1" => "sr:tonka01"},
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [unresolved] = MapperResultsIngestor.resolve_topology_records(records, unresolved_index)
      assert unresolved.local_device_id == "sr:tonka01"
      assert unresolved.neighbor_device_id == nil
      assert unresolved.metadata["source_target_uid"] == "default:192.168.10.154"

      reconciled_index = %{
        uid_to_uid: %{"sr:tonka01" => "sr:tonka01", "sr:aruba-10-154" => "sr:aruba-10-154"},
        ip_to_uid: %{
          "192.168.10.1" => "sr:tonka01",
          "192.168.10.154" => "sr:aruba-10-154"
        },
        name_to_uid: %{{"default", "aruba-24g-02"} => "sr:aruba-10-154"},
        mac_to_uid: %{}
      }

      [reconciled] = MapperResultsIngestor.resolve_topology_records(records, reconciled_index)
      assert reconciled.local_device_id == "sr:tonka01"
      assert reconciled.neighbor_device_id == "sr:aruba-10-154"
      assert reconciled.metadata["source_target_uid"] == "default:192.168.10.154"
    end

    test "neighbor binds via an identifier-graph-provided secondary MAC entry" do
      records = [
        %{
          local_device_id: "sr:switch",
          local_device_ip: "192.0.2.10",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: nil,
          neighbor_chassis_id: "aa:bb:cc:dd:ee:55"
        }
      ]

      # mac_to_uid entry as merged from platform.device_identifiers: the MAC is
      # a registered secondary identifier, not the device's primary ocsf mac.
      index = %{
        uid_to_uid: %{"sr:switch" => "sr:switch"},
        ip_to_uid: %{},
        name_to_uid: %{},
        mac_to_uid: %{"AABBCCDDEE55" => "sr:registered-owner"}
      }

      [resolved] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert resolved.neighbor_device_id == "sr:registered-owner"
    end

    test "defers alias_ip_to_uid for snmp-arp-fdb sightings with an unknown MAC while binding lldp" do
      records = [
        %{
          local_device_id: "sr:switch",
          local_device_ip: "192.0.2.10",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "198.51.100.77",
          neighbor_system_name: nil,
          neighbor_chassis_id: "a8:20:66:0d:e2:44",
          metadata: %{"source" => "snmp-arp-fdb", "confidence_reason" => "arp_fdb_port_mapping"}
        },
        %{
          local_device_id: "sr:switch",
          local_device_ip: "192.0.2.10",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: "198.51.100.78",
          neighbor_system_name: nil,
          neighbor_chassis_id: "a8:20:66:0d:e2:45",
          metadata: %{"source" => "lldp"}
        }
      ]

      index = %{
        uid_to_uid: %{"sr:switch" => "sr:switch"},
        ip_to_uid: %{},
        alias_ip_to_uid: %{
          "198.51.100.77" => "sr:aliased-endpoint",
          "198.51.100.78" => "sr:multihomed-router"
        },
        name_to_uid: %{},
        mac_to_uid: %{}
      }

      [fdb_record, lldp_record] = MapperResultsIngestor.resolve_topology_records(records, index)
      assert fdb_record.neighbor_device_id == nil
      assert lldp_record.neighbor_device_id == "sr:multihomed-router"
    end
  end

  describe "controller attachments with a shared, unregistered MAC" do
    setup do
      older = %{
        uid: "sr:archived-address",
        ip: "fdab:1234::14",
        mac: "02:ab:cf:15:21:11",
        partition: "example",
        hostname: nil,
        name: "sensor.example.test"
      }

      current = %{older | uid: "sr:preferred-address", ip: "192.0.2.71"}

      observation = %{
        local_device_id: "sr:access-point",
        local_device_ip: "192.0.2.70",
        neighbor_device_id: nil,
        neighbor_mgmt_addr: current.ip,
        neighbor_chassis_id: "02ab.cf15.2111",
        neighbor_system_name: older.name,
        partition: "example",
        protocol: "UniFi-API",
        metadata: %{"source" => "unifi-api-wireless-client"}
      }

      %{older: older, current: current, observation: observation}
    end

    test "matches both observed values on the same row across both resolution passes", ctx do
      %{older: older, current: current, observation: observation} = ctx
      other = %{current | uid: "sr:another-scope", partition: "different"}

      for rows <- [[older, current, other], [other, current, older, current]],
          source <- ["unifi-api-wireless-client", "unifi-api-wired-client"] do
        index = claimed_index(rows)
        record = %{observation | metadata: %{"source" => source}}
        [first] = MapperResultsIngestor.resolve_topology_records([record], index)
        [second] = MapperResultsIngestor.resolve_topology_records([first], index)
        assert first.neighbor_device_id == current.uid
        assert second.neighbor_device_id == current.uid

        [ipv6] =
          MapperResultsIngestor.resolve_topology_records(
            [%{record | neighbor_mgmt_addr: older.ip}],
            index
          )

        assert ipv6.neighbor_device_id == older.uid
      end
    end

    test "the ownership lookup decides the client whichever rows the general lookup saw", ctx do
      %{older: older, current: current, observation: observation} = ctx

      for general <- [[older], [current], [older, current], []] do
        index = MapperResultsIngestor.build_topology_device_index_maps(general)
        index = MapperResultsIngestor.index_client_owners([older, current], index)
        unknown = %{observation | neighbor_mgmt_addr: "192.0.2.99"}

        assert [current.uid, nil] ==
                 [observation, unknown]
                 |> MapperResultsIngestor.resolve_topology_records(index)
                 |> Enum.map(& &1.neighbor_device_id)
      end
    end

    test "does not promote an ambiguous client or fall through to its name or IP", ctx do
      %{older: older, current: current, observation: observation} = ctx
      duplicate = %{current | uid: "sr:second-claim"}
      stranger = %{current | uid: "sr:different-mac", mac: "02:ab:cf:15:21:12", ip: "192.0.2.81"}

      for {rows, record} <- [
            {[older, current, duplicate], observation},
            {[older, current, stranger], %{observation | neighbor_mgmt_addr: stranger.ip}},
            {[older, current], %{observation | neighbor_mgmt_addr: nil}},
            {[older, current], %{observation | partition: "elsewhere"}},
            {[older, current],
             put_in(observation, [:metadata, "confidence_reason"], "cross_device_arp_fdb_join")}
          ] do
        index = claimed_index(rows)
        [resolved] = MapperResultsIngestor.resolve_topology_records([record], index)
        assert is_nil(resolved.neighbor_device_id)
        assert resolved.local_device_id == observation.local_device_id

        for enabled <- [true, false] do
          assert %{endpoint: [], ip: []} =
                   MapperResultsIngestor.partition_topology_sighting_candidates(
                     [resolved],
                     enabled
                   )
        end
      end
    end

    test "equivalent spellings of one address identify or contest the same pair", ctx do
      %{older: older, current: current, observation: observation} = ctx

      resolve = fn rows, address ->
        record = %{observation | neighbor_mgmt_addr: address}
        [resolved] = MapperResultsIngestor.resolve_topology_records([record], claimed_index(rows))
        resolved.neighbor_device_id
      end

      spellings = ["fdab:1234::14", "fdab:1234:0:0:0:0:0:14", "FDAB:1234:0::0014"]

      for stored <- spellings, reported <- spellings do
        owner = %{older | ip: stored}
        assert resolve.([owner, current], reported) == older.uid
        assert resolve.([current, owner], reported) == older.uid

        for {twin, expected} <- [
              {%{current | uid: "sr:twin", ip: reported}, nil},
              {%{current | uid: "sr:twin", ip: reported, partition: "elsewhere"}, older.uid},
              {%{current | uid: "sr:twin", ip: "fdab:1234::15"}, older.uid}
            ] do
          assert resolve.([owner, current, twin], reported) == expected
          assert resolve.([twin, current, owner], reported) == expected
        end
      end

      assert resolve.([older, current], "::ffff:192.0.2.71") == current.uid
      assert resolve.([%{older | ip: "fe80::14"}, current], "fe80:0::14") == nil
      assert resolve.([%{older | ip: "unknown"}, current], "unknown") == nil
    end

    test "every MAC a device column lists competes for the client", ctx do
      %{older: older, current: current, observation: observation} = ctx
      other_mac = "02:ab:cf:15:21:99"

      for separator <- [",", "; ", " "],
          macs <- [[other_mac, current.mac], [current.mac, other_mac]] do
        listed = %{current | mac: Enum.join(macs, separator)}

        for rows <- [[older, listed], [listed, older]],
            {address, owner} <- [
              {current.ip, current.uid},
              {older.ip, older.uid},
              {"192.0.2.99", nil}
            ] do
          index = claimed_index(rows)
          record = %{observation | neighbor_mgmt_addr: address}
          [resolved] = MapperResultsIngestor.resolve_topology_records([record], index)
          assert resolved.neighbor_device_id == owner
        end
      end
    end

    test "an unavailable lookup leaves the client unresolved until ownership is known", ctx do
      %{older: older, current: current, observation: observation} = ctx
      explicit = %{observation | neighbor_device_id: "sr:explicit"}

      switch = %{
        observation
        | protocol: "SNMP-L2",
          metadata: %{"source" => "snmp-arp-fdb"}
      }

      records = [observation, explicit, switch]

      unregistered =
        without_database(fn -> MapperResultsIngestor.build_topology_device_index(records) end)

      unclaimed =
        without_database(fn ->
          [current]
          |> MapperResultsIngestor.build_topology_device_index_maps()
          |> MapperResultsIngestor.merge_client_owner_index(records)
        end)

      known = claimed_index([older, current])

      for index <- [
            MapperResultsIngestor.build_topology_device_index_maps([current], unregistered),
            unclaimed
          ] do
        [client, supplied, learned] =
          MapperResultsIngestor.resolve_topology_records(records, index)

        assert is_nil(client.neighbor_device_id)
        assert supplied.neighbor_device_id == "sr:explicit"
        assert learned.neighbor_device_id == current.uid

        for enabled <- [true, false] do
          assert %{endpoint: [], ip: []} =
                   MapperResultsIngestor.partition_topology_sighting_candidates([client], enabled)
        end

        [still_unknown] = MapperResultsIngestor.resolve_topology_records([client], index)
        assert is_nil(still_unknown.neighbor_device_id)
        assert still_unknown.metadata["ambiguous_client_mac"]
        [resolved] = MapperResultsIngestor.resolve_topology_records([client], known)
        assert resolved.neighbor_device_id == current.uid
        refute Map.has_key?(resolved.metadata, "ambiguous_client_mac")
      end

      [client, supplied, _learned] =
        MapperResultsIngestor.resolve_topology_records(records, unregistered)

      assert is_nil(client.neighbor_device_id)
      assert supplied.neighbor_device_id == "sr:explicit"
    end

    test "a loaded registration still names its client when column claims are unavailable", ctx do
      %{current: current, observation: observation} = ctx

      registered = %{
        uid_to_uid: %{},
        name_to_uid: %{},
        ip_to_uid: %{},
        mac_to_uid: %{"02ABCF152111" => "sr:registered"},
        client_owners: %{"02ABCF152111" => %{{:registered, "example"} => "sr:registered"}}
      }

      index =
        without_database(fn ->
          [current]
          |> MapperResultsIngestor.build_topology_device_index_maps(registered)
          |> MapperResultsIngestor.merge_client_owner_index([observation])
        end)

      [local, foreign] =
        MapperResultsIngestor.resolve_topology_records(
          [observation, %{observation | partition: "elsewhere"}],
          index
        )

      assert local.neighbor_device_id == "sr:registered"
      assert is_nil(foreign.neighbor_device_id)
    end

    test "preserves explicit UIDs and identifier graph ownership", ctx do
      %{older: older, current: current, observation: observation} = ctx

      base = %{
        uid_to_uid: %{},
        name_to_uid: %{},
        ip_to_uid: %{},
        mac_to_uid: %{"02ABCF152111" => "sr:registered"},
        client_owners: %{"02ABCF152111" => %{{:registered, "example"} => "sr:registered"}}
      }

      index = claimed_index([older, current], base)
      explicit = %{observation | neighbor_device_id: "sr:explicit"}

      [registered, supplied] =
        MapperResultsIngestor.resolve_topology_records([observation, explicit], index)

      assert registered.neighbor_device_id == "sr:registered"
      assert supplied.neighbor_device_id == "sr:explicit"
    end
  end

  describe "build_topology_device_index_maps/2 (identifier precedence)" do
    test "identifier-derived base entries win over ocsf direct-column rows" do
      base = %{
        uid_to_uid: %{},
        ip_to_uid: %{"192.0.2.50" => "sr:identifier-ip-device"},
        name_to_uid: %{},
        mac_to_uid: %{"AABBCCDDEE55" => "sr:identifier-mac-device"}
      }

      rows = [
        %{
          uid: "sr:ocsf-device",
          ip: "192.0.2.50",
          name: nil,
          hostname: nil,
          mac: "AA:BB:CC:DD:EE:55",
          metadata: %{"identity_state" => "canonical"}
        }
      ]

      index = MapperResultsIngestor.build_topology_device_index_maps(rows, base)

      assert index.mac_to_uid["AABBCCDDEE55"] == "sr:identifier-mac-device"
      assert index.ip_to_uid["192.0.2.50"] == "sr:identifier-ip-device"
      # The ocsf row still fills keys the identifier graph does not claim.
      assert index.uid_to_uid["sr:ocsf-device"] == "sr:ocsf-device"
    end

    test "ocsf rows remain the fallback for keys absent from the identifier graph" do
      rows = [
        %{
          uid: "sr:ocsf-device",
          ip: "192.0.2.51",
          name: nil,
          hostname: nil,
          mac: "AA:BB:CC:DD:EE:56",
          metadata: %{"sys_name" => "edge-rtr-01.example.com"}
        }
      ]

      index = MapperResultsIngestor.build_topology_device_index_maps(rows)

      assert index.mac_to_uid["AABBCCDDEE56"] == "sr:ocsf-device"
      assert index.ip_to_uid["192.0.2.51"] == "sr:ocsf-device"
      assert index.name_to_uid[{"default", "edge-rtr-01.example.com"}] == "sr:ocsf-device"
      assert index.name_to_uid[{"default", "edge-rtr-01"}] == "sr:ocsf-device"
    end
  end

  describe "topology_device_lookup_queries/5" do
    test "skips empty lookup buckets and returns indexed per-bucket queries" do
      assert MapperResultsIngestor.topology_device_lookup_queries(
               [],
               ["192.0.2.1"],
               ["sr:1"],
               ["rtr01"],
               ["AABBCCDDEEFF"]
             ) ==
               []

      assert MapperResultsIngestor.topology_device_lookup_queries(["default"], [], [], [], []) ==
               []

      [ip_query] =
        MapperResultsIngestor.topology_device_lookup_queries(
          ["default"],
          ["192.0.2.1"],
          [],
          [],
          []
        )

      {ip_sql, ip_params} = compile_sql(ip_query)
      assert ip_sql =~ ~s|NOT (o0."ip" IS NULL)|
      assert ip_sql =~ ~s("ip" != '')
      assert ip_sql =~ ~s("ip" = ANY()
      assert ip_params == [["default"], ["192.0.2.1"]]

      [uid_query] =
        MapperResultsIngestor.topology_device_lookup_queries(["default"], [], ["sr:1"], [], [])

      {uid_sql, uid_params} = compile_sql(uid_query)
      assert uid_sql =~ ~s("uid" = ANY()
      assert uid_params == [["default"], ["sr:1"]]

      [name_query] =
        MapperResultsIngestor.topology_device_lookup_queries(["default"], [], [], ["rtr01"], [])

      {name_sql, name_params} = compile_sql(name_query)
      refute name_sql =~ "REGEXP_REPLACE"
      assert name_sql =~ "btrim("
      assert name_sql =~ "split_part("
      assert name_sql =~ "sys_name"
      assert name_sql =~ "sysName"
      assert name_sql =~ "&& CAST("
      assert name_params == [["default"], ["rtr01"]]

      [mac_query] =
        MapperResultsIngestor.topology_device_lookup_queries(["default"], [], [], [], [
          "AABBCCDDEEFF"
        ])

      {mac_sql, mac_params} = compile_sql(mac_query)
      assert mac_sql =~ ~s|NOT (o0."mac" IS NULL)|
      assert mac_sql =~ "regexp_split_to_array(upper(translate("
      assert mac_sql =~ "upper(translate("
      assert mac_sql =~ "= ANY(CAST("
      assert mac_params == [["default"], ["AABBCCDDEEFF"], ["AABBCCDDEEFF"]]

      all_queries =
        MapperResultsIngestor.topology_device_lookup_queries(
          ["default"],
          ["192.0.2.1"],
          ["sr:1"],
          ["rtr01"],
          ["AABBCCDDEEFF"]
        )

      assert length(all_queries) == 4
    end

    defp compile_sql(query) do
      {planned, params, _key} = Planner.plan(query, :all, Postgres)
      {cast_params, _dump_params} = Enum.unzip(params)
      {normalized, _select} = Planner.normalize(planned, :all, Postgres, 0)
      {IO.iodata_to_binary(Ecto.Adapters.Postgres.Connection.all(normalized)), cast_params}
    end
  end

  describe "topology name resolution (partition-scoped uniqueness)" do
    test "leaves neighbor unresolved with reason on ambiguous short or full name" do
      devices = [
        %{
          uid: "sr:core-01",
          partition: "site-a",
          ip: "192.0.2.1",
          name: "core01.a.example.com",
          hostname: "core01.a.example.com",
          mac: "00:00:5e:00:53:01",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:sw01-a",
          partition: "site-a",
          ip: "192.0.2.10",
          name: "sw01.a.example.com",
          hostname: "sw01.a.example.com",
          mac: "00:00:5e:00:53:10",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:sw01-b",
          partition: "site-a",
          ip: "192.0.2.11",
          name: "sw01.b.example.com",
          hostname: "sw01.b.example.com",
          mac: "00:00:5e:00:53:11",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:dup-1",
          partition: "site-a",
          ip: "192.0.2.20",
          name: "leaf01.a.example.com",
          hostname: "leaf01.a.example.com",
          mac: "00:00:5e:00:53:20",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:dup-2",
          partition: "site-a",
          ip: "192.0.2.21",
          name: "leaf01.a.example.com",
          hostname: "leaf01.a.example.com",
          mac: "00:00:5e:00:53:21",
          metadata: %{"identity_state" => "canonical"}
        }
      ]

      index = MapperResultsIngestor.build_topology_device_index_maps(devices)

      assert index.name_to_uid[{"site-a", "sw01"}] == :ambiguous
      assert index.name_to_uid[{"site-a", "sw01.a.example.com"}] == "sr:sw01-a"
      assert index.name_to_uid[{"site-a", "sw01.b.example.com"}] == "sr:sw01-b"
      assert index.name_to_uid[{"site-a", "leaf01.a.example.com"}] == :ambiguous
      assert index.name_to_uid[{"site-a", "leaf01"}] == :ambiguous

      records = [
        %{
          local_device_id: "sr:core-01",
          local_device_ip: "192.0.2.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "sw01",
          neighbor_chassis_id: nil,
          partition: "site-a",
          metadata: %{}
        },
        %{
          local_device_id: "sr:core-01",
          local_device_ip: "192.0.2.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "leaf01.a.example.com",
          neighbor_chassis_id: nil,
          partition: "site-a",
          metadata: %{}
        },
        %{
          local_device_id: "sr:core-01",
          local_device_ip: "192.0.2.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "sw01.a.example.com",
          neighbor_chassis_id: nil,
          partition: "site-a",
          metadata: %{}
        }
      ]

      [ambiguous_short, ambiguous_full, unique_full] =
        MapperResultsIngestor.resolve_topology_records(records, index)

      assert ambiguous_short.neighbor_device_id == nil
      assert ambiguous_short.metadata["neighbor_resolution_reason"] == "ambiguous_name"
      assert ambiguous_full.neighbor_device_id == nil
      assert ambiguous_full.metadata["neighbor_resolution_reason"] == "ambiguous_name"
      assert unique_full.neighbor_device_id == "sr:sw01-a"
      refute Map.has_key?(unique_full.metadata, "neighbor_resolution_reason")
    end

    test "keeps same-named devices isolated across partitions and single device unique" do
      devices = [
        %{
          uid: "sr:sw01-a",
          partition: "site-a",
          ip: "192.0.2.10",
          name: "sw01.example.com",
          hostname: "sw01.example.com",
          mac: "00:00:5e:00:53:10",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:sw01-b",
          partition: "site-b",
          ip: "192.0.2.10",
          name: "sw01.example.com",
          hostname: "sw01.example.com",
          mac: "00:00:5e:00:53:11",
          metadata: %{"identity_state" => "canonical"}
        }
      ]

      index = MapperResultsIngestor.build_topology_device_index_maps(devices)

      assert index.name_to_uid[{"site-a", "sw01.example.com"}] == "sr:sw01-a"
      assert index.name_to_uid[{"site-a", "sw01"}] == "sr:sw01-a"
      assert index.name_to_uid[{"site-b", "sw01.example.com"}] == "sr:sw01-b"
      assert index.name_to_uid[{"site-b", "sw01"}] == "sr:sw01-b"

      records = [
        %{
          local_device_id: "sr:core-a",
          local_device_ip: "192.0.2.1",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "sw01",
          neighbor_chassis_id: nil,
          partition: "site-a",
          metadata: %{}
        },
        %{
          local_device_id: "sr:core-b",
          local_device_ip: "192.0.2.2",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "sw01",
          neighbor_chassis_id: nil,
          partition: "site-b",
          metadata: %{}
        },
        %{
          local_device_id: "sr:core-c",
          local_device_ip: "192.0.2.3",
          neighbor_device_id: nil,
          neighbor_mgmt_addr: nil,
          neighbor_system_name: "sw01",
          neighbor_chassis_id: nil,
          partition: "site-c",
          metadata: %{}
        }
      ]

      [in_a, in_b, in_c] = MapperResultsIngestor.resolve_topology_records(records, index)

      assert in_a.neighbor_device_id == "sr:sw01-a"
      assert in_b.neighbor_device_id == "sr:sw01-b"
      assert in_c.neighbor_device_id == nil
      refute Map.has_key?(in_c.metadata, "neighbor_resolution_reason")
    end

    test "chassis MAC still resolves when neighbor system name is ambiguous" do
      devices = [
        %{
          uid: "sr:core-01",
          partition: "default",
          ip: "192.0.2.1",
          name: "core01.example.com",
          hostname: "core01.example.com",
          mac: "00:00:5e:00:53:01",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:sw01-a",
          partition: "default",
          ip: "192.0.2.10",
          name: "sw01.a.example.com",
          hostname: "sw01.a.example.com",
          mac: "00:00:5e:00:53:10",
          metadata: %{"identity_state" => "canonical"}
        },
        %{
          uid: "sr:sw01-b",
          partition: "default",
          ip: "192.0.2.11",
          name: "sw01.b.example.com",
          hostname: "sw01.b.example.com",
          mac: "00:00:5e:00:53:11",
          metadata: %{"identity_state" => "canonical"}
        }
      ]

      index = MapperResultsIngestor.build_topology_device_index_maps(devices)
      assert index.name_to_uid[{"default", "sw01"}] == :ambiguous

      [resolved] =
        MapperResultsIngestor.resolve_topology_records(
          [
            %{
              local_device_id: "sr:core-01",
              local_device_ip: "192.0.2.1",
              neighbor_device_id: nil,
              neighbor_mgmt_addr: nil,
              neighbor_system_name: "sw01",
              neighbor_chassis_id: "00:00:5e:00:53:11",
              partition: "default",
              metadata: %{"neighbor_resolution_reason" => "ambiguous_name"}
            }
          ],
          index
        )

      assert resolved.neighbor_device_id == "sr:sw01-b"
      refute Map.has_key?(resolved.metadata, "neighbor_resolution_reason")
    end

    test "an ambiguous-name neighbor with an unknown address or MAC is never promoted" do
      devices =
        for {uid, name, n} <- [
              {"sr:core-01", "core01.example.com", 1},
              {"sr:sw01-a", "sw01.a.example.com", 10},
              {"sr:sw01-b", "sw01.b.example.com", 11}
            ] do
          %{
            uid: uid,
            partition: "default",
            ip: "192.0.2.#{n}",
            name: name,
            hostname: name,
            mac: "00:00:5e:00:53:#{n}",
            metadata: %{}
          }
        end

      index = MapperResultsIngestor.build_topology_device_index_maps(devices)

      sighting = %{
        local_device_id: "sr:core-01",
        local_device_ip: "192.0.2.1",
        neighbor_device_id: nil,
        neighbor_mgmt_addr: "198.51.100.20",
        neighbor_system_name: "sw01",
        neighbor_chassis_id: "00:00:5e:00:53:99",
        protocol: "LLDP",
        partition: "default",
        metadata: %{"source" => "lldp"}
      }

      unnamed = %{sighting | neighbor_system_name: "rtr09"}

      [ambiguous, unknown] =
        MapperResultsIngestor.resolve_topology_records([sighting, unnamed], index)

      assert ambiguous.neighbor_device_id == nil
      assert ambiguous.metadata["neighbor_resolution_reason"] == "ambiguous_name"
      assert unknown.neighbor_device_id == nil

      assert %{endpoint: [], ip: []} =
               MapperResultsIngestor.partition_topology_sighting_candidates([ambiguous], true)

      assert %{ip: []} =
               MapperResultsIngestor.partition_topology_sighting_candidates([ambiguous], false)

      assert %{endpoint: [^unknown]} =
               MapperResultsIngestor.partition_topology_sighting_candidates([unknown], true)

      assert %{ip: [^unknown]} =
               MapperResultsIngestor.partition_topology_sighting_candidates([unknown], false)
    end
  end

  describe "topology_candidate_metadata/1" do
    test "builds freshness and confidence metadata for topology-only endpoint sightings" do
      ts = ~U[2026-02-15 12:30:00Z]

      metadata =
        MapperResultsIngestor.topology_candidate_metadata(%{
          timestamp: ts,
          neighbor_mgmt_addr: "192.168.10.96",
          local_device_id: "sr:aruba-10-154",
          protocol: "LLDP",
          metadata: %{
            "confidence_tier" => "medium",
            "confidence_score" => 66,
            "confidence_reason" => "port_neighbor_inference"
          }
        })

      assert metadata["topology_last_seen_at"] == "2026-02-15T12:30:00Z"
      assert metadata["topology_last_seen_neighbor_ip"] == "192.168.10.96"
      assert metadata["topology_last_seen_from_device_id"] == "sr:aruba-10-154"
      assert metadata["topology_last_seen_protocol"] == "lldp"
      assert metadata["topology_last_seen_confidence_tier"] == "medium"
      assert metadata["topology_last_seen_confidence_score"] == "66"
      assert metadata["topology_last_seen_confidence_reason"] == "port_neighbor_inference"
    end
  end

  describe "infer_wireguard_tunnel_links/3" do
    test "infers farm01 to tonka01 wireguard edge from matching tunnel interface name" do
      now = DateTime.truncate(DateTime.utc_now(), :second)

      records = [
        %{
          timestamp: now,
          agent_id: "agent-1",
          gateway_id: "gw-1",
          partition: "default",
          protocol: "SNMP-L2",
          local_device_id: "sr:farm01",
          local_device_ip: "192.168.2.1",
          neighbor_device_id: "sr:uswagg",
          neighbor_mgmt_addr: "192.168.1.87"
        }
      ]

      interfaces = [
        %{
          device_id: "sr:farm01",
          timestamp: now,
          if_name: "wgsts1000",
          if_descr: "wgsts1000",
          ip_addresses: ["192.168.0.0"]
        },
        %{
          device_id: "sr:tonka01",
          timestamp: now,
          if_name: "wgsts1000",
          if_descr: "wgsts1000",
          ip_addresses: ["192.168.0.1"]
        }
      ]

      devices = [
        %{
          uid: "sr:farm01",
          ip: "192.168.2.1",
          name: "farm01",
          hostname: "farm01",
          type: "router",
          type_id: 12
        },
        %{
          uid: "sr:tonka01",
          ip: "192.168.10.1",
          name: "tonka01",
          hostname: "tonka01",
          type: "router",
          type_id: 12
        }
      ]

      [inferred] =
        MapperResultsIngestor.infer_wireguard_tunnel_links(records, interfaces, devices)

      assert inferred.protocol == "wireguard-derived"
      assert inferred.local_device_id == "sr:farm01"
      assert inferred.neighbor_device_id == "sr:tonka01"
      assert inferred.local_if_name == "wgsts1000"
      assert inferred.metadata["source"] == "wireguard-derived"
      assert inferred.metadata["evidence_class"] == "direct-logical"
      assert inferred.metadata["tunnel_name"] == "wgsts1000"
    end

    test "does not add duplicate wireguard edges when one already exists" do
      now = DateTime.truncate(DateTime.utc_now(), :second)

      records = [
        %{
          timestamp: now,
          agent_id: "agent-1",
          gateway_id: "gw-1",
          partition: "default",
          protocol: "wireguard",
          local_device_id: "sr:farm01",
          local_device_ip: "192.168.2.1",
          neighbor_device_id: "sr:tonka01",
          neighbor_mgmt_addr: "192.168.10.1"
        }
      ]

      interfaces = [
        %{
          device_id: "sr:farm01",
          timestamp: now,
          if_name: "wgsts1000",
          if_descr: nil,
          ip_addresses: ["192.168.0.0"]
        },
        %{
          device_id: "sr:tonka01",
          timestamp: now,
          if_name: "wgsts1000",
          if_descr: nil,
          ip_addresses: ["192.168.0.1"]
        }
      ]

      devices = [
        %{
          uid: "sr:farm01",
          ip: "192.168.2.1",
          name: "farm01",
          hostname: "farm01",
          type: "router",
          type_id: 12
        },
        %{
          uid: "sr:tonka01",
          ip: "192.168.10.1",
          name: "tonka01",
          hostname: "tonka01",
          type: "router",
          type_id: 12
        }
      ]

      assert MapperResultsIngestor.infer_wireguard_tunnel_links(records, interfaces, devices) ==
               []
    end

    test "infers multi-site and mismatched-name wireguard links from /31 and /30 transit pairs" do
      now = DateTime.truncate(DateTime.utc_now(), :second)

      records = [
        %{
          timestamp: now,
          agent_id: "agent-1",
          gateway_id: "gw-1",
          partition: "default",
          protocol: "SNMP-L2",
          local_device_id: "sr:site-a",
          local_device_ip: "192.0.2.1",
          neighbor_device_id: "sr:sw-a",
          neighbor_mgmt_addr: "192.0.2.2"
        }
      ]

      interfaces = [
        %{
          device_id: "sr:site-a",
          timestamp: now,
          if_name: "wgsts1000",
          if_descr: "wgsts1000",
          ip_addresses: ["198.51.100.0"]
        },
        %{
          device_id: "sr:site-b",
          timestamp: now,
          if_name: "wgsts1001",
          if_descr: "wgsts1001",
          ip_addresses: ["198.51.100.1"]
        },
        %{
          device_id: "sr:site-a",
          timestamp: now,
          if_name: "wgsts1002",
          if_descr: "wgsts1002",
          ip_addresses: ["203.0.113.1"]
        },
        %{
          device_id: "sr:site-c",
          timestamp: now,
          if_name: "wgsts1000",
          if_descr: "wgsts1000",
          ip_addresses: ["203.0.113.2"]
        }
      ]

      devices = [
        %{
          uid: "sr:site-a",
          ip: "192.0.2.1",
          name: "site-a",
          hostname: "site-a",
          type: "router",
          type_id: 12
        },
        %{
          uid: "sr:site-b",
          ip: "192.0.2.10",
          name: "site-b",
          hostname: "site-b",
          type: "router",
          type_id: 12
        },
        %{
          uid: "sr:site-c",
          ip: "192.0.2.20",
          name: "site-c",
          hostname: "site-c",
          type: "router",
          type_id: 12
        }
      ]

      inferred = MapperResultsIngestor.infer_wireguard_tunnel_links(records, interfaces, devices)

      pairs =
        Enum.map(
          inferred,
          &{&1.local_device_id, &1.neighbor_device_id, &1.local_if_name, &1.neighbor_port_id}
        )

      assert {"sr:site-a", "sr:site-b", "wgsts1000", "wgsts1001"} in pairs
      assert {"sr:site-a", "sr:site-c", "wgsts1002", "wgsts1000"} in pairs
      assert length(inferred) == 2
    end
  end

  describe "topology metric bootstrap helpers" do
    test "topology_metric_bootstrap_targets/1 returns unique positive if_index targets" do
      records = [
        %{local_device_id: "sr:uswagg", local_if_index: 8},
        %{"local_device_id" => "sr:uswagg", "local_if_index" => 8},
        %{local_device_id: "sr:uswpro24-a", local_if_index: 19},
        %{local_device_id: "sr:bad", local_if_index: 0},
        %{local_device_id: nil, local_if_index: 7}
      ]

      assert MapSet.new(MapperResultsIngestor.topology_metric_bootstrap_targets(records)) ==
               MapSet.new([{"sr:uswagg", 8}, {"sr:uswpro24-a", 19}])
    end

    test "topology_metric_bootstrap_enabled?/2 honors metadata override" do
      records = [
        %{
          metadata: %{
            "topology_interface_metrics_autobootstrap_enabled" => "false"
          }
        }
      ]

      assert MapperResultsIngestor.topology_metric_bootstrap_enabled?(records, true) == false
      assert MapperResultsIngestor.topology_metric_bootstrap_enabled?(records, false) == false
    end

    test "merge_required_topology_metrics/1 adds required metrics without duplication" do
      selected =
        MapperResultsIngestor.merge_required_topology_metrics([
          "ifInOctets",
          "ifHCInOctets",
          "ifOutOctets"
        ])

      assert "ifInOctets" in selected
      assert "ifInUcastPkts" in selected
      assert "ifOutOctets" in selected
      assert "ifOutUcastPkts" in selected
      assert Enum.count(selected, &(&1 == "ifInOctets")) == 1
      assert Enum.count(selected, &(&1 == "ifOutOctets")) == 1
      assert "ifHCInOctets" in selected
    end

    test "merge_required_topology_metrics/2 adds HC metrics when interface supports them" do
      interface = %{
        available_metrics: [
          %{"name" => "ifInOctets"},
          %{"name" => "ifOutOctets"},
          %{"name" => "ifHCInOctets"},
          %{"name" => "ifHCOutOctets"}
        ]
      }

      selected = MapperResultsIngestor.merge_required_topology_metrics([], interface)

      assert "ifInOctets" in selected
      assert "ifOutOctets" in selected
      assert "ifHCInOctets" in selected
      assert "ifHCOutOctets" in selected
      assert "ifHCInUcastPkts" in selected
      assert "ifHCOutUcastPkts" in selected
    end

    test "merge_required_topology_metrics is idempotent for already-configured selections" do
      initial = [
        "ifInOctets",
        "ifOutOctets",
        "ifInUcastPkts",
        "ifOutUcastPkts",
        "ifHCInOctets"
      ]

      once = MapperResultsIngestor.merge_required_topology_metrics(initial)
      twice = MapperResultsIngestor.merge_required_topology_metrics(once)

      assert twice == once
    end

    test "topology_interface_settings_patch/2 returns no-op when already enabled and complete" do
      existing = %{
        metrics_enabled: true,
        metrics_selected: ["ifInOctets", "ifOutOctets", "ifInUcastPkts", "ifOutUcastPkts"]
      }

      assert MapperResultsIngestor.topology_interface_settings_patch(existing, nil) == nil
    end

    test "topology_interface_settings_patch/2 enables metrics when disabled" do
      existing = %{
        metrics_enabled: false,
        metrics_selected: ["ifInOctets", "ifOutOctets", "ifInUcastPkts", "ifOutUcastPkts"]
      }

      assert MapperResultsIngestor.topology_interface_settings_patch(existing, nil) == %{
               metrics_enabled: true,
               metrics_selected: ["ifInOctets", "ifOutOctets", "ifInUcastPkts", "ifOutUcastPkts"]
             }
    end

    test "topology_interface_settings_patch/2 reconciles missing metrics and keeps existing extras" do
      existing = %{metrics_enabled: true, metrics_selected: ["ifHCInOctets"]}

      assert MapperResultsIngestor.topology_interface_settings_patch(existing, nil) == %{
               metrics_enabled: true,
               metrics_selected: [
                 "ifHCInOctets",
                 "ifInOctets",
                 "ifInUcastPkts",
                 "ifOutOctets",
                 "ifOutUcastPkts"
               ]
             }
    end
  end

  describe "valid_alias_ip?/1" do
    test "accepts routable addresses of both families" do
      # Captured from a production router's ipAddressTable walk.
      for ip <- [
            "152.117.116.178",
            "192.168.1.1",
            "2001:470:c0b5:1::1",
            "fd2f:420a:24b1:1:f692:bfff:fe75:c72a"
          ] do
        assert MapperResultsIngestor.valid_alias_ip?(ip), "expected #{ip} to be aliasable"
      end
    end

    test "rejects loopback and unspecified addresses in both families" do
      for ip <- ["127.0.0.1", "127.1.2.3", "::1", "::", "0.0.0.0", "", nil] do
        refute MapperResultsIngestor.valid_alias_ip?(ip), "expected #{inspect(ip)} to be rejected"
      end
    end

    test "rejects link-local, which is an interface property and not an identity" do
      # Every device has these, and a vendor that puts a fixed fe80::1 on each
      # router would otherwise let DIRE merge all of them into one device.
      # Reading a router's ipAddressTable returns roughly fifteen of them, so
      # this is the difference between a handful of aliases and a fleet-wide
      # over-merge.
      for ip <- [
            "fe80::1",
            "fe80::f692:bfff:fe75:c72a",
            "febf::1",
            "169.254.1.1"
          ] do
        refute MapperResultsIngestor.valid_alias_ip?(ip), "expected #{ip} to be rejected"
      end
    end

    test "rejects values that are not addresses at all" do
      for value <- ["not-an-ip", "hostname.local", "1.2.3.4.5"] do
        refute MapperResultsIngestor.valid_alias_ip?(value)
      end
    end

    # Documents existing behaviour rather than endorsing it. :inet.parse_address
    # accepts BSD inet_aton shorthand, so "192.168.1" parses as 192.168.0.1 --
    # a DIFFERENT address than the string that gets stored as the alias. Such an
    # alias can never match a flow endpoint, because the stored text is not the
    # address. Reachable only from an agent reporting a malformed address, and
    # tightening it risks rejecting non-canonical forms that legitimately work
    # today, so it is recorded here rather than changed as a side effect of the
    # IPv6 work. Loopback shorthand IS still caught: "0x7f000001" parses to
    # 127.0.0.1 and hits the loopback clause.
    test "inet_aton shorthand is accepted, which is a known wart" do
      assert MapperResultsIngestor.valid_alias_ip?("192.168.1")
      refute MapperResultsIngestor.valid_alias_ip?("0x7f000001")
    end
  end

  describe "alias_ips_for_role/3" do
    # This is the mapper producer, not AliasPolicy itself. A test of
    # valid_alias_ip?/1 does not prove the mapper still consults it when it
    # decides which addresses become identity aliases. GitHub #4022.
    test "a router does not emit link-local interface addresses as identity aliases" do
      assert MapperResultsIngestor.alias_ips_for_role(
               "router",
               "192.168.1.1",
               ["fe80::1", "fe80::f692:bfff:fe75:c72a", "febf::1", "10.0.0.1"]
             ) == ["192.168.1.1", "10.0.0.1"]
    end

    test "a non-router whose only address is link-local gets no identity alias" do
      assert MapperResultsIngestor.alias_ips_for_role("host", "fe80::1", ["192.168.1.1"]) == []
    end

    test "IPv4 link-local (APIPA) is also excluded" do
      assert MapperResultsIngestor.alias_ips_for_role(
               "router",
               "169.254.1.1",
               ["192.168.1.1"]
             ) == ["192.168.1.1"]
    end

    test "excludes IPv4 limited and directed broadcast addresses from identity aliases" do
      assert MapperResultsIngestor.alias_ips_for_role(
               "router",
               "192.0.2.1",
               [
                 "192.0.2.255",
                 "198.51.100.1",
                 "198.51.101.255",
                 "203.0.113.255",
                 "255.255.255.255"
               ],
               ["192.0.2.1/24", "198.51.100.1/23", "203.0.113.1/16"]
             ) == ["192.0.2.1", "198.51.100.1", "203.0.113.255"]
    end

    test "keeps a .255 host whose interface reports a wider prefix" do
      assert MapperResultsIngestor.alias_ips_for_role(
               "router",
               "203.0.113.1",
               ["203.0.113.255"],
               ["203.0.113.1/16"]
             ) == ["203.0.113.1", "203.0.113.255"]
    end

    test "normalize_interface strips broadcast IPv4 addresses while preserving unicast and link-local" do
      result =
        MapperResultsIngestor.normalize_interface(%{
          "device_id" => "sr:router-01",
          "device_ip" => "192.0.2.1",
          "if_index" => 2,
          "if_name" => "eth0",
          "ip_addresses" => ["192.0.2.1", "192.0.2.255", "fe80::1", "255.255.255.255"],
          "metadata" => %{"ip_cidrs" => "192.0.2.1/24"}
        })

      assert result.ip_addresses == ["192.0.2.1", "fe80::1"]
    end

    test "normalize_interface seeds oper status transition fields for up, down, and missing status" do
      observed_at = ~U[2026-12-24 09:00:00.123456Z]

      up =
        MapperResultsIngestor.normalize_interface(%{
          "device_id" => "sr:router-01",
          "device_ip" => "192.0.2.1",
          "if_index" => 1,
          "if_name" => "eth0",
          "if_oper_status" => 1,
          "timestamp" => DateTime.to_iso8601(observed_at)
        })

      assert up.oper_status_changed_at == ~U[2026-12-24 09:00:00.000000Z]
      assert up.prev_if_oper_status == nil
      assert up.last_up_at == ~U[2026-12-24 09:00:00.000000Z]

      down =
        MapperResultsIngestor.normalize_interface(%{
          "device_id" => "sr:router-01",
          "device_ip" => "192.0.2.1",
          "if_index" => 2,
          "if_name" => "eth1",
          "if_oper_status" => 2,
          "timestamp" => DateTime.to_iso8601(observed_at)
        })

      assert down.oper_status_changed_at == ~U[2026-12-24 09:00:00.000000Z]
      assert down.prev_if_oper_status == nil
      assert down.last_up_at == nil

      unknown =
        MapperResultsIngestor.normalize_interface(%{
          "device_id" => "sr:router-01",
          "device_ip" => "192.0.2.1",
          "if_index" => 3,
          "if_name" => "eth2",
          "timestamp" => DateTime.to_iso8601(observed_at)
        })

      assert unknown.oper_status_changed_at == nil
      assert unknown.prev_if_oper_status == nil
      assert unknown.last_up_at == nil
    end

    test "Interface upsert actions track oper status transitions without overwriting them via upsert_fields" do
      for action_name <- [:observe_host, :observe_mapper] do
        action = Ash.Resource.Info.action(ServiceRadar.Inventory.Interface, action_name)
        assert action.upsert? == true
        assert action.upsert_identity == :unique_interface

        for field <- [:oper_status_changed_at, :prev_if_oper_status, :last_up_at] do
          assert field in action.accept
          refute field in action.upsert_fields
        end

        refute :if_oper_status in action.upsert_fields

        assert Enum.any?(action.changes, fn
                 %{change: {ServiceRadar.Inventory.Changes.OperStatusTransition, _}} -> true
                 _ -> false
               end)
      end
    end
  end

  describe "find_device_uid_by_alias/3" do
    test "does not treat leftover link-local or broadcast :ip rows as merge evidence" do
      assert {:ok, nil} =
               MapperResultsIngestor.find_device_uid_by_alias("fe80::1", "default", nil)

      assert {:ok, nil} =
               MapperResultsIngestor.find_device_uid_by_alias("169.254.1.1", "default", nil)

      assert {:ok, nil} =
               MapperResultsIngestor.find_device_uid_by_alias("255.255.255.255", "default", nil)

      assert {:ok, nil} =
               MapperResultsIngestor.find_device_uid_by_alias("192.0.2.255/24", "default", nil)
    end
  end

  describe "mapper run diagnostics parsing" do
    test "parse_run_status_message/1 decodes mapper_job_id and job_id variants and defaults omitted counts" do
      ts = "2026-12-25T17:00:00Z"

      assert {:ok,
              %{
                job_id: "11111111-1111-1111-1111-111111111111",
                discovery_id: "disc-1",
                trigger_source: "schedule",
                status: :error,
                error: "2/2 seeds failed",
                interface_count: 0,
                agent_id: "agent-site-a",
                partition: "site-a",
                completed_at: ~U[2026-12-25 17:00:00Z]
              }} =
               MapperResultsIngestor.parse_run_status_message(%{
                 agent_id: "agent-site-a",
                 partition: "site-a",
                 message:
                   Jason.encode!(%{
                     "mapper_job_id" => "11111111-1111-1111-1111-111111111111",
                     "discovery_id" => "disc-1",
                     "trigger_source" => "schedule",
                     "status" => "error",
                     "error" => "2/2 seeds failed",
                     "completed_at" => ts
                   })
               })

      assert {:ok,
              %{
                job_id: "22222222-2222-2222-2222-222222222222",
                status: :success,
                interface_count: 42,
                partition: "default"
              }} =
               MapperResultsIngestor.parse_run_status_message(%{
                 message:
                   Jason.encode!(%{
                     "mapper_job_id" => "22222222-2222-2222-2222-222222222222",
                     "status" => "success",
                     "interface_count" => 42,
                     "completed_at" => ts
                   })
               })

      assert {:error, _} =
               MapperResultsIngestor.parse_run_status_message(%{
                 message: Jason.encode!(%{"status" => "error"})
               })

      assert {:error, _} =
               MapperResultsIngestor.parse_run_status_message(%{
                 message: Jason.encode!(%{"mapper_job_id" => "id-1", "status" => "unknown"})
               })

      assert {:error, _} =
               MapperResultsIngestor.parse_run_status_message(%{
                 message: Jason.encode!(%{"job_id" => "id-1", "status" => "success"})
               })

      assert {:error, _} =
               MapperResultsIngestor.parse_run_status_message(%{
                 message: Jason.encode!(%{"mapper_job_id" => "id-1", "trigger_source" => "sweep"})
               })
    end

    test "extract_job_run_summaries/2 groups trigger sources, error metadata, counts, and newest timestamps" do
      fallback_now = ~U[2026-12-25 17:10:00Z]
      job_sweep = "11111111-1111-1111-1111-111111111111"
      job_mixed = "22222222-2222-2222-2222-222222222222"

      updates = [
        %{
          "timestamp" => "2026-12-25T17:01:00Z",
          "metadata" => %{
            "mapper_job_id" => job_sweep,
            "trigger_source" => "sweep"
          }
        },
        %{
          "timestamp" => "2026-12-25T17:03:00Z",
          "metadata" => %{
            "mapper_job_id" => job_sweep,
            "trigger_source" => "sweep"
          }
        },
        %{
          "timestamp" => "2026-12-25T17:02:00Z",
          "metadata" => %{
            "mapper_job_id" => job_mixed,
            "trigger_source" => "sweep",
            "mapper_run_error" => "1/2 seeds failed",
            "mapper_run_interface_count" => "17"
          }
        },
        %{
          "metadata" => %{
            "mapper_job_id" => job_mixed,
            "trigger_source" => "schedule",
            "mapper_run_interface_count" => "50"
          }
        }
      ]

      summaries = MapperResultsIngestor.extract_job_run_summaries(updates, fallback_now)

      assert summaries[job_sweep] == %{
               count: 2,
               sweep_only?: true,
               run_error: nil,
               run_interface_count: nil,
               update_ts: ~U[2026-12-25 17:03:00Z]
             }

      assert summaries[job_mixed] == %{
               count: 2,
               sweep_only?: false,
               run_error: nil,
               run_interface_count: 50,
               update_ts: ~U[2026-12-25 17:02:00Z]
             }
    end

    test "stale_run?/2 detects strictly older candidate timestamps at second precision" do
      base = ~U[2026-12-25 17:05:00Z]
      assert MapperResultsIngestor.stale_run?(base, ~U[2026-12-25 17:04:59Z])
      refute MapperResultsIngestor.stale_run?(base, ~U[2026-12-25 17:05:00Z])
      refute MapperResultsIngestor.stale_run?(base, ~U[2026-12-25 17:05:01Z])
      refute MapperResultsIngestor.stale_run?(nil, ~U[2026-12-25 17:04:59Z])
      refute MapperResultsIngestor.stale_run?(base, nil)
    end

    test "build_job_run_attrs/4 records :error on topology bulk failure without touching interface count" do
      ts = ~U[2026-12-25 17:06:00Z]
      job_id = "33333333-3333-3333-3333-333333333333"
      job = %{id: job_id, last_run_status: :success, discovery_type: :topology}

      summary = %{
        count: 2,
        sweep_only?: false,
        run_error: nil,
        run_interface_count: nil,
        update_ts: ts
      }

      tuple_ctx =
        MapperResultsIngestor.build_run_context(
          status: :error,
          source_kind: :topology,
          error: {:db_error, :timeout}
        )

      tuple_attrs = MapperResultsIngestor.build_job_run_attrs(job, job_id, summary, tuple_ctx)

      assert tuple_attrs == %{
               last_run_at: ts,
               last_run_status: :error,
               last_run_error: "{:db_error, :timeout}"
             }

      refute Map.has_key?(tuple_attrs, :last_run_interface_count)

      string_ctx =
        MapperResultsIngestor.build_run_context(
          status: :error,
          source_kind: :topology,
          error: "topology insert failed"
        )

      assert MapperResultsIngestor.build_job_run_attrs(job, job_id, summary, string_ctx) == %{
               last_run_at: ts,
               last_run_status: :error,
               last_run_error: "topology insert failed"
             }
    end

    test "build_job_run_attrs/4 on topology success preserves existing :error and initializes nil on :topology" do
      ts = ~U[2026-12-25 17:07:00Z]
      job_id = "44444444-4444-4444-4444-444444444444"
      ctx = MapperResultsIngestor.build_run_context(status: :success, source_kind: :topology)

      summary = %{
        count: 1,
        sweep_only?: false,
        run_error: nil,
        run_interface_count: nil,
        update_ts: ts
      }

      errored_job = %{id: job_id, last_run_status: :error, discovery_type: :topology}

      assert MapperResultsIngestor.build_job_run_attrs(errored_job, job_id, summary, ctx) == %{
               last_run_at: ts
             }

      fresh_topology_job = %{id: job_id, last_run_status: nil, discovery_type: :topology}

      assert MapperResultsIngestor.build_job_run_attrs(fresh_topology_job, job_id, summary, ctx) ==
               %{
                 last_run_at: ts,
                 last_run_status: :success,
                 last_run_error: nil
               }
    end
  end

  describe "remap_interface_records/2" do
    test "rewrites stale device ids and clears prior classification fields on redirect" do
      records = [
        %{
          device_id: "sr:source",
          interface_uid: "ifindex:1",
          classifications: ["wan"],
          classification_meta: %{"rule" => "source-only"},
          classification_source: "rules"
        },
        %{
          device_id: "sr:sibling",
          interface_uid: "ifindex:2",
          classifications: ["lan"],
          classification_meta: %{"rule" => "keep"},
          classification_source: "rules"
        }
      ]

      remapped =
        MapperResultsIngestor.remap_interface_records(records, %{
          "sr:source" => "sr:survivor",
          "sr:sibling" => "sr:sibling"
        })

      assert [redirected, untouched] = remapped
      assert redirected.device_id == "sr:survivor"
      assert redirected.interface_uid == "ifindex:1"
      refute Map.has_key?(redirected, :classifications)
      refute Map.has_key?(redirected, :classification_meta)
      refute Map.has_key?(redirected, :classification_source)

      assert untouched == Enum.at(records, 1)
      assert MapperResultsIngestor.remap_interface_records(records, %{}) == records
    end
  end

  describe "filter_persisted_interfaces/2" do
    test "keeps only accepted records confirmed in the bulk result" do
      accepted = [
        %{device_id: "sr:a", interface_uid: "ifindex:1", metadata: %{"mapper_job_id" => "j1"}},
        %{device_id: "sr:b", interface_uid: "ifindex:2", metadata: %{"mapper_job_id" => "j1"}}
      ]

      bulk_result = %Ash.BulkResult{
        status: :success,
        records: [%{device_id: "sr:b", interface_uid: "ifindex:2"}]
      }

      assert MapperResultsIngestor.filter_persisted_interfaces(accepted, bulk_result) == [
               Enum.at(accepted, 1)
             ]

      assert MapperResultsIngestor.filter_persisted_interfaces(accepted, %Ash.BulkResult{
               status: :success,
               records: []
             }) == []

      assert MapperResultsIngestor.filter_persisted_interfaces(accepted, %Ash.BulkResult{
               status: :error,
               records: nil
             }) == []
    end
  end

  describe "combine_interface_attempt_results/2" do
    test "preserves committed attempt-1 records when retry fails" do
      first = %{
        written_records: [%{device_id: "sr:a", interface_uid: "ifindex:1"}],
        grouped_updates: [%{device_id: "sr:a"}]
      }

      empty = %{written_records: [], grouped_updates: []}

      assert MapperResultsIngestor.combine_interface_attempt_results(first, {:error, :db_down}) ==
               {:partial_error, first, :db_down}

      assert MapperResultsIngestor.combine_interface_attempt_results(empty, {:error, :db_down}) ==
               {:error, :db_down}
    end
  end

  describe "build_job_run_attrs/4 with prefer_accepted_count_jobs" do
    test "uses persisted count when a job had withheld records and keeps full count otherwise" do
      ts = DateTime.truncate(DateTime.utc_now(), :second)
      job_id = "job-partial"
      full_job_id = "job-full"
      summary = %{sweep_only?: false, run_error: nil, run_interface_count: 5, update_ts: ts}

      ctx =
        MapperResultsIngestor.build_run_context(
          status: :success,
          source_kind: :interfaces,
          accepted_counts: %{job_id => 1, full_job_id => 1},
          prefer_accepted_count_jobs: MapSet.new([job_id])
        )

      partial_attrs =
        MapperResultsIngestor.build_job_run_attrs(%{}, job_id, summary, ctx)

      full_attrs =
        MapperResultsIngestor.build_job_run_attrs(%{}, full_job_id, summary, ctx)

      assert partial_attrs.last_run_interface_count == 1
      assert full_attrs.last_run_interface_count == 5
    end
  end

  describe "topology fence helpers" do
    test "topology_record_device_ids/1 returns distinct non-empty endpoints" do
      assert MapperResultsIngestor.topology_record_device_ids(%{
               local_device_id: "sr:a",
               neighbor_device_id: "sr:b"
             }) == ["sr:a", "sr:b"]

      assert MapperResultsIngestor.topology_record_device_ids(%{
               local_device_id: "sr:a",
               neighbor_device_id: "sr:a"
             }) == ["sr:a"]

      assert MapperResultsIngestor.topology_record_device_ids(%{
               local_device_id: "sr:a",
               neighbor_device_id: ""
             }) == ["sr:a"]
    end

    test "remap_topology_record/2 rewrites local and neighbor endpoints independently" do
      record = %{local_device_id: "sr:src", neighbor_device_id: "sr:peer"}

      assert MapperResultsIngestor.remap_topology_record(record, %{"sr:src" => "sr:dst"}) == %{
               local_device_id: "sr:dst",
               neighbor_device_id: "sr:peer"
             }

      assert MapperResultsIngestor.remap_topology_record(record, %{}) == record
    end

    test "live_topology_retry_ids/3 preserves fresh and redirected live endpoints while ignoring absent peers" do
      stale_records = [
        %{local_device_id: "sr:src", neighbor_device_id: "sr:fresh-peer"},
        %{local_device_id: "sr:local", neighbor_device_id: "sr:absent-peer"}
      ]

      pins = %{
        "sr:src" => 1,
        "sr:fresh-peer" => 1,
        "sr:local" => 2,
        "sr:absent-peer" => :absent
      }

      remap = %{"sr:src" => "sr:survivor"}

      assert MapperResultsIngestor.live_topology_retry_ids(stale_records, pins, remap) ==
               MapSet.new(["sr:survivor", "sr:fresh-peer", "sr:local"])
    end

    test "combine_topology_attempt_results/2 preserves attempt-1 links when retry fails" do
      first = %{surviving: [%{local_device_id: "sr:a"}], rejected: []}
      empty = %{surviving: [], rejected: []}

      assert MapperResultsIngestor.combine_topology_attempt_results(first, {:error, :db_down}) ==
               {:partial_error, first, :db_down}

      assert MapperResultsIngestor.combine_topology_attempt_results(empty, {:error, :db_down}) ==
               {:error, :db_down}
    end
  end

  defp claimed_index(rows, base \\ nil) do
    index =
      if base,
        do: MapperResultsIngestor.build_topology_device_index_maps(rows, base),
        else: MapperResultsIngestor.build_topology_device_index_maps(rows)

    MapperResultsIngestor.index_client_owners(rows, index)
  end

  defp without_database(fun) do
    previous =
      Repo.put_dynamic_repo(:"mapper_ingestor_unavailable_#{System.unique_integer([:positive])}")

    try do
      fun.()
    after
      Repo.put_dynamic_repo(previous)
    end
  end
end
