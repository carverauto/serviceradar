defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsInventoryTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals

  describe "parse_message/1" do
    test "returns nil on invalid JSON" do
      row =
        AnalyticsSignals.parse_message(%{
          data: "not-json",
          metadata: %{subject: "siem.events.peer"}
        })

      assert row == nil
    end

    test "uses deterministic ID for identical payloads" do
      payload = %{
        "event_id" => "stable-id",
        "timestamp" => "2026-02-16T12:20:00Z",
        "severity" => "medium"
      }

      metadata = %{subject: "siem.events.peer", received_at: DateTime.utc_now()}
      message = %{data: Jason.encode!(payload), metadata: metadata}

      row1 = AnalyticsSignals.parse_message(message)
      row2 = AnalyticsSignals.parse_message(message)

      assert row1.id == row2.id
    end

    test "normalizes inventory package-change signals as a first-class causal domain" do
      payload = %{
        "event_id" => "inventory:agent-a:scan-a:added:coord-hash",
        "signal_type" => "inventory",
        "event_type" => "added",
        "timestamp" => "2026-06-02T12:00:00Z",
        "severity" => "low",
        "signal_domain" => "inventory",
        "message" => "endpoint package added",
        "device_uid" => "sr:test-device",
        "package" => %{
          "purl_canonical" => "pkg:deb/debian/nginx@1.24.0?arch=amd64",
          "cpes" => ["cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:*"]
        }
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{subject: "signals.analytics.inventory.added", received_at: DateTime.utc_now()}
      }

      row = AnalyticsSignals.parse_message(message)
      replayed_row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.id == replayed_row.id
      assert row.type_uid == 100_813
      assert row.metadata["signal_type"] == "inventory"
      assert row.metadata["primary_domain"] == "inventory"
      assert row.metadata["signal_domains"] == ["inventory"]
      assert row.metadata["event_type"] == "added"
      assert row.metadata["source"]["subject"] == "signals.analytics.inventory.added"

      assert row.metadata["explainability"]["source_signal_refs"] == [
               "inventory:agent-a:scan-a:added:coord-hash"
             ]

      assert row.device == %{}
    end

    test "emits inventory vulnerability matches as OCSF vulnerability findings" do
      payload = %{
        "event_id" => "inventory-vuln:agent-a:scan-a:CVE-2026-1234:coord-hash",
        "signal_type" => "inventory",
        "event_type" => "vulnerability_match",
        "timestamp" => "2026-06-02T12:30:00Z",
        "signal_domain" => "inventory",
        "device_uid" => "sr:test-device",
        "cvss_score" => 9.8,
        "cve" => "CVE-2026-1234",
        "package" => %{
          "package_manager" => "dpkg",
          "name" => "nginx",
          "version" => "1.24.0-2ubuntu7",
          "purl_canonical" => "pkg:deb/ubuntu/nginx@1.24.0-2ubuntu7?arch=amd64",
          "cpes" => ["cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:*"]
        }
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{
          subject: "signals.analytics.inventory.vulnerability_match",
          received_at: DateTime.utc_now()
        }
      }

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.class_uid == 2002
      assert row.category_uid == 2
      assert row.type_uid == 200_201
      assert row.activity_id == 1
      assert row.severity_id == 5
      assert row.severity == "Critical"
      assert row.device == %{"uid" => "sr:test-device"}
      assert row.metadata["signal_type"] == "inventory"
      assert row.metadata["primary_domain"] == "security"
      assert row.metadata["service_radar"]["source_type"] == "endpoint_inventory"
      assert row.metadata["service_radar"]["addon_id"] == "endpoint-inventory"
      assert row.metadata["service_radar"]["device_uid"] == "sr:test-device"
      assert row.metadata["service_radar"]["ocsf_class"] == "vulnerability_finding"
      assert "security" in row.metadata["signal_domains"]
      assert "inventory" in row.metadata["signal_domains"]
      assert %{"type" => "cve", "id" => "CVE-2026-1234"} in row.metadata["grouped_contexts"]

      assert %{
               "type" => "package",
               "id" => "pkg:deb/ubuntu/nginx@1.24.0-2ubuntu7?arch=amd64"
             } in row.metadata["grouped_contexts"]

      assert row.metadata["vulnerability_finding"]["cvss_score"] == 9.8
      assert row.metadata["vulnerability_finding"]["cve"] == "CVE-2026-1234"
      assert row.unmapped["package"]["name"] == "nginx"
    end

    test "accepts actionable assessment opens and lifecycle resolutions" do
      base = %{
        "event_id" => "endpoint-vulnerability-assessment:11111111-1111-4111-8111-111111111111",
        "signal_type" => "inventory",
        "event_type" => "vulnerability_assessment",
        "finding_type" => "vulnerability",
        "timestamp" => "2026-09-02T12:30:00Z",
        "device_uid" => "sr:test-device",
        "cve_id" => "CVE-2099-9001",
        "assessment_status" => "active",
        "assessment" => "confirmed",
        "disposition" => "affected",
        "status" => "open",
        "finding_status" => "open",
        "package" => %{"identity_key" => "pkgid:v1:test", "name" => "starling-fetch"}
      }

      open_row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(base),
          metadata: %{
            subject: "signals.analytics.inventory.vulnerability_assessment",
            received_at: DateTime.utc_now()
          }
        })

      assert open_row.status == "open"
      assert open_row.activity_id == 1
      assert open_row.activity_name == "Create"

      resolved_row =
        AnalyticsSignals.parse_message(%{
          data:
            Jason.encode!(%{
              base
              | "status" => "resolved",
                "finding_status" => "resolved",
                "disposition" => "fixed"
            }),
          metadata: %{
            subject: "signals.analytics.inventory.vulnerability_assessment",
            received_at: DateTime.utc_now()
          }
        })

      assert resolved_row.id == open_row.id
      assert resolved_row.status == "resolved"
      assert resolved_row.activity_id == 3
      assert resolved_row.activity_name == "Close"
      assert resolved_row.type_uid == 200_203
    end

    test "withholds a candidate assessment presented as an open finding" do
      payload = %{
        "event_id" => "endpoint-vulnerability-assessment:22222222-2222-4222-8222-222222222222",
        "signal_type" => "inventory",
        "event_type" => "vulnerability_assessment",
        "finding_type" => "vulnerability",
        "timestamp" => "2026-09-02T12:30:00Z",
        "device_uid" => "sr:test-device",
        "cve_id" => "CVE-2099-9002",
        "assessment_status" => "active",
        "assessment" => "candidate",
        "disposition" => "unknown",
        "status" => "open",
        "finding_status" => "open"
      }

      assert AnalyticsSignals.parse_message(%{
               data: Jason.encode!(payload),
               metadata: %{
                 subject: "signals.analytics.inventory.vulnerability_assessment",
                 received_at: DateTime.utc_now()
               }
             }) == nil
    end

    test "suppresses inventory vulnerability findings without canonical device UID" do
      payload = %{
        "event_id" => "inventory-vuln:agent-a:scan-a:CVE-2026-1234:coord-hash",
        "signal_type" => "inventory",
        "event_type" => "vulnerability_match",
        "timestamp" => "2026-06-02T12:30:00Z",
        "cvss_score" => 9.8,
        "cve" => "CVE-2026-1234",
        "package" => %{"name" => "nginx", "version" => "1.24.0-2ubuntu7"}
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.inventory.vulnerability_match",
            received_at: DateTime.utc_now()
          }
        })

      assert row == nil
    end

    test "includes grouped contexts and explainability metadata" do
      payload = %{
        "event_id" => "ctx-1",
        "timestamp" => "2026-02-16T12:20:00Z",
        "severity" => "high",
        "signal_domains" => ["routing", "security"],
        "security_zones" => ["zone-a", "zone-b"],
        "bgp_prefix_groups" => ["as64512-core"]
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{subject: "siem.events.peer", received_at: DateTime.utc_now()}
      }

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.metadata["primary_domain"] == "security"
      assert row.metadata["signal_domains"] == ["routing", "security"]
      assert length(row.metadata["grouped_contexts"]) == 3
      assert row.metadata["explainability"]["primary_domain"] == "security"
      assert row.metadata["explainability"]["source_signal_refs"] == ["ctx-1"]
      assert row.metadata["guardrails"]["contexts_truncated"] == false
    end

    test "enforces grouped context guardrail truncation" do
      zones = Enum.map(1..40, &"zone-#{&1}")

      payload = %{
        "event_id" => "ctx-truncate",
        "timestamp" => "2026-02-16T12:20:00Z",
        "severity" => "medium",
        "signal_domain" => "security",
        "security_zones" => zones
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{subject: "siem.events.alert", received_at: DateTime.utc_now()}
      }

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert length(row.metadata["grouped_contexts"]) == 32
      assert row.metadata["guardrails"]["contexts_truncated"] == true
      assert row.metadata["guardrails"]["input_context_count"] == 40
      assert row.metadata["guardrails"]["applied_context_count"] == 32
    end

    test "normalizes routing correlation keys for topology joins" do
      payload = %{
        "event_id" => "join-1",
        "timestamp" => "2026-02-16T12:20:00Z",
        "severity" => "critical",
        "deviceId" => "router-edge-01",
        "peer_ip" => "198.51.100.77",
        "peerAsn" => "64522",
        "localAsn" => 64_512,
        "prefix" => "203.0.113.0/24",
        "vrf" => "default"
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{subject: "siem.events.update", received_at: DateTime.utc_now()}
      }

      row = AnalyticsSignals.parse_message(message)

      assert row
      assert row.metadata["source_identity"]["device_uid"] == "router-edge-01"
      assert row.metadata["routing_correlation"]["local_asn"] == 64_512
      assert row.metadata["routing_correlation"]["peer_asn"] == 64_522
      assert row.metadata["routing_correlation"]["vrf"] == "default"
      assert row.metadata["routing_correlation"]["prefix"] == "203.0.113.0/24"
      assert "router-edge-01" in row.metadata["routing_correlation"]["topology_keys"]
      assert "198.51.100.77" in row.metadata["explainability"]["routing_topology_keys"]
    end

    test "uses explicit event_type when provided by collector payload" do
      payload = %{
        "event_id" => "evt-typed-1",
        "event_type" => "route_withdraw",
        "timestamp" => "2026-02-16T12:21:00Z",
        "severity" => "low"
      }

      message = %{
        data: Jason.encode!(payload),
        metadata: %{subject: "siem.events.peer_down", received_at: DateTime.utc_now()}
      }

      row = AnalyticsSignals.parse_message(message)
      assert row
      assert row.metadata["event_type"] == "route_withdraw"
    end
  end
end
