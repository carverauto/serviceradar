defmodule ServiceRadar.Inventory.AssetClassificationTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.AgentConfig.Compilers.VisibilityCompiler
  alias ServiceRadar.Inventory.AssetClassification
  alias ServiceRadar.Inventory.ClassificationRulePack
  alias ServiceRadar.Inventory.DeviceEnrichmentRules
  alias ServiceRadar.Inventory.Discovery.Decoders.AssetClassification, as: Decoder
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Inventory.Sync.Enrichment
  alias ServiceRadar.Inventory.Sync.SourcePolicy
  alias ServiceRadar.Inventory.VisibilityProfile

  @synthetic_sha256 "eeeef6b025f62b3cc08268f9c01acda8b2135b2a7b07ee2520fe9fd9070eae2b"

  describe "ClassificationRulePack" do
    test "loads bundled rule pack and verifies detached SHA-256 digest" do
      assert {:ok, pack} = ClassificationRulePack.load_bundled()
      assert pack.schema_version == 1
      assert pack.pack_version == "2026.12.1"
      assert pack.sha256 == @synthetic_sha256
      assert length(pack.rules) >= 10
    end

    test "rejects tampered rule pack whose bytes do not match detached digest" do
      json = ~s({"schema_version":1,"pack_version":"1.0","rules":[]})

      assert {:error, {:digest_mismatch, _}} =
               ClassificationRulePack.load_from_json(json, String.duplicate("0", 64))
    end

    test "fuses multiple evidence families and caps confidence on disagreement" do
      {:ok, pack} = ClassificationRulePack.load_bundled()

      ctx = %{
        "onvif_types" => ["NetworkVideoTransmitter"],
        "observed_protocols" => ["rtsp", "ipp"],
        "observed_at" => "2026-12-27T12:00:00Z"
      }

      result = ClassificationRulePack.evaluate(pack, ctx)
      assert result.device_class == "ip_camera"
      assert result.disagreement == true
      assert result.confidence <= AssetClassification.disagreement_confidence_cap()
      assert Enum.any?(result.evidence, &(&1["disagreement"] == true))
    end

    test "DeviceEnrichmentRules exposes bundled rule pack info" do
      info = DeviceEnrichmentRules.rule_pack_info()
      assert info.pack_version == "2026.12.1"
      assert info.sha256 == @synthetic_sha256
      assert info.rule_count >= 10
    end

    test "emits bounded classification_chain and suppresses OUI authority for randomized MACs" do
      {:ok, pack} = ClassificationRulePack.load_bundled()

      ctx = %{
        "observed_protocols" => ["modbus_tcp"],
        "ot_role" => "server",
        "onvif_types" => ["NetworkVideoTransmitter"],
        "source_agent_id" => "agent-pve-01",
        "interface" => "vmbr0",
        "observed_at" => "2026-12-30T12:00:00Z"
      }

      result = ClassificationRulePack.evaluate(pack, ctx)
      chain = result.classification_chain

      assert chain["rule_pack_id"] == "serviceradar-passive-default"
      assert chain["rule_pack_version"] == "2026.12.1"
      assert chain["winning_family"] == "ot_identity"
      assert chain["confidence_tier"] == ClassificationRulePack.confidence_tier(result.confidence)
      assert length(chain["signals"]) <= ClassificationRulePack.max_chain_signals()

      assert [winner | _rest] = chain["signals"]
      assert winner["family"] == "ot_identity"
      assert winner["selected"] == true
      assert winner["source_agent_id"] == "agent-pve-01"
      assert winner["interface"] == "vmbr0"

      oui_pack = %{
        schema_version: 1,
        pack_version: "test.1",
        sha256: String.duplicate("a", 64),
        rules: [
          %{
            id: "oui-synthetic",
            enabled: true,
            family: "oui",
            priority: 100,
            confidence: 50,
            match: %{"protocols_contains" => ["dhcp"]},
            set: %{"asset_class" => "printer"},
            signal_hint: "protocols_contains"
          }
        ]
      }

      assert ClassificationRulePack.evaluate(oui_pack, %{
               "observed_protocols" => ["dhcp"],
               "mac" => "00:00:5e:00:53:10"
             })

      assert is_nil(
               ClassificationRulePack.evaluate(oui_pack, %{
                 "observed_protocols" => ["dhcp"],
                 "mac" => "02:00:5e:00:53:44",
                 "mac_randomized" => true
               })
             )

      assert is_nil(
               ClassificationRulePack.evaluate(oui_pack, %{
                 "observed_protocols" => ["dhcp"],
                 "mac" => "02:00:5e:00:53:44"
               })
             )
    end

    test "mdns_reflector?/1 suppresses bare mDNS service rules while keeping real printers" do
      {:ok, pack} = ClassificationRulePack.load_bundled()

      reflector_services = [
        "_ipp._tcp",
        "_airplay._tcp",
        "_hap._tcp",
        "_matter._tcp",
        "_adisk._tcp",
        "_companion-link._tcp"
      ]

      assert ClassificationRulePack.mdns_reflector?(reflector_services)
      assert ClassificationRulePack.mdns_reflector?(Enum.join(reflector_services, ","))
      assert ClassificationRulePack.mdns_reflector?(%{"device_role" => "router"})
      assert ClassificationRulePack.mdns_reflector?(%{"type" => "Access Point"})
      refute ClassificationRulePack.mdns_reflector?(["_ipp._tcp", "_http._tcp"])
      refute ClassificationRulePack.mdns_reflector?(["_ipp._tcp", "_airplay._tcp"])

      assert is_nil(
               ClassificationRulePack.evaluate(pack, %{"mdns_services" => reflector_services})
             )

      assert is_nil(
               ClassificationRulePack.evaluate(pack, %{
                 "device_role" => "router",
                 "mdns_services" => ["_ipp._tcp", "_http._tcp"]
               })
             )

      printer =
        ClassificationRulePack.evaluate(pack, %{"mdns_services" => ["_ipp._tcp", "_http._tcp"]})

      assert printer.device_class == "printer"
      assert printer.rule_id == "mdns-service-printer"
    end

    test "merge_classification_metadata/2 evicts stale bare mdns-service-* keys on infra/reflector devices and keeps real printers" do
      stale_metadata = %{
        "device_class" => "printer",
        "classification_pack_version" => "2026.12.1",
        "classification_chain" => %{
          "winning_rule_id" => "mdns-service-printer",
          "winning_family" => "mdns"
        },
        "classification_evidence" => [
          %{"family" => "mdns", "rule_id" => "mdns-service-printer", "asset_class" => "printer"},
          %{"family" => "snmp", "rule_id" => "snmp-vendor-match", "asset_class" => "router"}
        ]
      }

      for extra <- [
            %{"type" => "Router"},
            %{"type" => "Access Point"},
            %{"device_role" => "switch"},
            %{"device_role" => "gateway"},
            %{"mdns.ambiguous_model" => "true"},
            %{"mdns.service_types" => "_ipp._tcp,_airplay._tcp,_hap._tcp"}
          ] do
        merged = Enrichment.merge_classification_metadata(Map.merge(stale_metadata, extra), %{})

        refute Map.has_key?(merged, "device_class"), "expected eviction for #{inspect(extra)}"
        refute Map.has_key?(merged, "classification_chain")
        refute Map.has_key?(merged, "classification_pack_version")

        assert Enum.map(merged["classification_evidence"], & &1["rule_id"]) == [
                 "snmp-vendor-match"
               ]
      end

      # When a non-bare-mDNS chain replaces the stale mDNS chain, the new chain
      # and class win while stale mdns-service-* evidence is still removed.
      new_chain = %{
        "winning_rule_id" => "ubiquiti-router-udm",
        "winning_family" => "snmp"
      }

      replaced =
        Enrichment.merge_classification_metadata(
          Map.put(stale_metadata, "type", "Router"),
          %{
            device_class: "router",
            pack_version: "2026.12.2",
            classification_chain: new_chain,
            evidence: [%{"family" => "snmp", "rule_id" => "ubiquiti-router-udm"}]
          }
        )

      assert replaced["device_class"] == "router"
      assert replaced["classification_pack_version"] == "2026.12.2"
      assert replaced["classification_chain"] == new_chain

      refute Enum.any?(
               replaced["classification_evidence"],
               &(&1["rule_id"] == "mdns-service-printer")
             )

      # Non-reflector real printer keeps its mdns-service-printer classification intact.
      printer =
        Enrichment.merge_classification_metadata(
          Map.merge(stale_metadata, %{
            "type" => "Printer",
            "mdns.service_types" => "_ipp._tcp,_http._tcp",
            "mdns.ambiguous_model" => "false"
          }),
          %{}
        )

      assert printer["device_class"] == "printer"
      assert printer["classification_pack_version"] == "2026.12.1"
      assert printer["classification_chain"] == stale_metadata["classification_chain"]
      assert length(printer["classification_evidence"]) == 2
    end
  end

  describe "Decoders.AssetClassification" do
    test "decodes synthetic batch, bounds protocols/evidence, strips randomized MACs, and drops identity" do
      many_protocols =
        Enum.map(1..40, &"proto_#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

      many_evidence =
        Enum.map(1..20, fn idx ->
          %{
            "family" => "fam_#{idx}",
            "rule_id" => "rule_#{idx}",
            "weight" => idx,
            "observed_at_unix_nano" => 1_700_000_000_000_000_000 + idx
          }
        end)

      payload =
        Jason.encode!(%{
          "schema" => "serviceradar.netprobe.asset_classification.v1",
          "rule_pack_version" => "2026.12.1",
          "rule_pack_sha256" => @synthetic_sha256,
          "generated_at_unix_nano" => 1_700_000_000_000_000_000,
          "dropped_since_last" => 2,
          "observations" => [
            %{
              "interface_index" => 2,
              "mac" => "00:00:5e:00:53:10",
              "ip" => "192.0.2.50",
              "agent_id" => "spoofed-agent",
              "source" => "spoofed-source",
              "partition" => "spoofed-partition",
              "asset_class" => "plc",
              "purdue_level" => 1,
              "vendor_name" => "Acme Controls",
              "model" => "PLC-100",
              "firmware_version" => "4.2.1",
              "confidence" => 88,
              "disagreement" => false,
              "observed_protocols" => many_protocols,
              "matched_rule_ids" => ["ot-plc-modbus"],
              "evidence_sources" => many_evidence,
              "captured_hostname" => "plc-01.example.com"
            },
            %{
              "interface_index" => 2,
              "mac" => "02:00:5e:00:53:44",
              "ip" => "192.0.2.51",
              "asset_class" => "mobile",
              "confidence" => 70,
              "observed_protocols" => ["dhcp"]
            },
            %{
              "interface_index" => 2,
              "mac" => "02:00:5e:00:53:45",
              "asset_class" => "mobile",
              "confidence" => 70
            }
          ]
        })

      assert {:ok, [plc, randomized], stats} = Decoder.decode(payload)
      assert stats.entries == 3
      assert stats.observations == 2
      assert stats.skipped_no_anchor == 1
      assert stats.randomized_mac_stripped == 2

      refute Map.has_key?(plc, "agent_id")
      refute Map.has_key?(plc, "source")
      refute Map.has_key?(plc, "partition")
      assert plc["mac"] == "00:00:5e:00:53:10"
      assert plc["ip"] == "192.0.2.50"
      assert plc["hostname"] == "plc-01.example.com"
      assert plc["metadata"]["device_class"] == "plc"
      assert plc["metadata"]["purdue_level"] == 1
      assert plc["metadata"]["firmware_version"] == "4.2.1"
      assert length(plc["metadata"]["observed_protocols"]) == 32
      assert length(plc["metadata"]["classification_evidence"]) == 16

      refute Map.has_key?(randomized, "mac")
      refute Map.has_key?(randomized["metadata"], "mac")
      assert randomized["ip"] == "192.0.2.51"
    end

    test "rejects unexpected schema" do
      payload =
        Jason.encode!(%{"schema" => "serviceradar.netprobe.other.v1", "observations" => []})

      assert {:error, {:unexpected_schema, _}} = Decoder.decode(payload)
    end
  end

  describe "SourcePolicy and AttributeStrength precedence" do
    test "enforces enrichment_only and observer_agent_source for netprobe_asset_classification" do
      update = %{
        source: "passive-netprobe",
        metadata: %{"identity_source" => "netprobe_asset_classification"}
      }

      assert SourcePolicy.enrichment_only_source?(update)
      assert SourcePolicy.observer_agent_source?(update)
      refute SourcePolicy.sufficient_to_create?(update)
      refute SourcePolicy.include_agent_identifier?(update, %{agent_id: "agent-01"})
    end

    test "passive vendor writes stay strictly at oui rank 2 below hardware and manual" do
      update = %{
        source: "passive-netprobe",
        metadata: %{
          "identity_source" => "netprobe_asset_classification",
          "passive_classification" => %{
            "device_class" => "printer",
            "vendor_name" => "HP",
            "model" => "LaserJet-Synthetic"
          }
        }
      }

      inferred = Enrichment.infer_vendor_and_model(update, %{})
      assert inferred.vendor == "HP"
      assert inferred.vendor_class == :oui
      assert inferred.model == "LaserJet-Synthetic"

      passive_tag = AttributeStrength.vendor_tag(inferred.vendor_class, update)
      assert passive_tag == %{"source" => "passive-netprobe", "strength" => 2}

      # Equal-rank ieee_oui write from a different source blocks overwrite.
      oui_stored = %{"vendor" => %{"source" => "ieee_oui", "strength" => 2}}
      refute AttributeStrength.accepted?(oui_stored, %{"vendor" => passive_tag}, "vendor", true)

      # Authoritative hardware (armis) blocks passive overwrite.
      armis_stored = %{"vendor" => %{"source" => "armis", "strength" => 3}}
      refute AttributeStrength.accepted?(armis_stored, %{"vendor" => passive_tag}, "vendor", true)

      # Empty vendor group accepts passive DPI at oui rank 2.
      assert AttributeStrength.accepted?(%{}, %{"vendor" => passive_tag}, "vendor", false)

      # Later manual override beats passive DPI.
      manual_tag = %{"vendor" => AttributeStrength.tag("vendor", :manual, "manual")}
      assert AttributeStrength.accepted?(%{"vendor" => passive_tag}, manual_tag, "vendor", true)
    end
  end

  describe "VisibilityCompiler passive classification defaults" do
    test "defaults budgets, allow_passive_host_creation, and capture flags to safe off values" do
      profile = %VisibilityProfile{
        id: "prof-1",
        name: "synthetic-profile",
        enabled: true,
        capture_interfaces: ["eth0"],
        fingerprint: %{"tcp" => true, "tls" => true, "http" => true},
        dpi: %{
          "enabled" => true,
          "protocols" => ["dhcp", "modbus_tcp", "profinet_dcp"]
        },
        flow_attribution: %{"tcp" => false, "udp" => false, "quic" => false},
        process_snapshot_interval_s: 0,
        sample_interval_ms: 1000
      }

      compiled = VisibilityCompiler.compile_profile(profile, "192.0.2.10")
      dpi = compiled["dpi"]

      assert "dhcpv4_asset" in dpi["protocols"]
      assert "modbus_tcp" in dpi["protocols"]
      assert "profinet_dcp" in dpi["protocols"]
      assert dpi["max_events_per_sec"] == 0
      assert dpi["cpu_budget_pct"] == 0
      assert dpi["allow_passive_host_creation"] == false

      assert dpi["capture"] == %{
               "dhcp_hostname" => false,
               "dhcp_vendor_class" => false,
               "http_uri" => false
             }
    end
  end
end
