defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Fingerprints

  @moduletag :db_free

  describe "passive_fingerprint_rows/1" do
    test "renders OS and Recog cards for license_clean data without empty TCP/TLS/HTTP shells" do
      row = %{
        "metadata" => %{
          "passive_fingerprint" => %{
            "source" => "passive-netprobe",
            "interface" => "eth0",
            "observed_at" => "2026-06-01T08:15:00Z",
            "os" => %{
              "name" => "Ubuntu",
              "family" => "Linux",
              "version_range" => "22.04-24.04",
              "confidence" => 0.875,
              "source" => "passive-netprobe",
              "observed_at" => "2026-06-01T08:15:00Z"
            },
            "recog" => %{
              "ssh" => %{
                "product" => "OpenSSH",
                "version" => "9.6",
                "os_family" => "Linux"
              }
            }
          }
        },
        "os" => %{
          "passive_fingerprint" => %{
            "family" => "Linux",
            "name" => "Ubuntu",
            "version_range" => "22.04-24.04",
            "confidence" => 0.875,
            "source" => "serviceradar-license-clean"
          }
        }
      }

      rows = Fingerprints.passive_fingerprint_rows(row)
      protocols = Enum.map(rows, & &1.protocol)

      assert protocols == ["OS", "Recog SSH"]

      os_card = Enum.find(rows, &(&1.protocol == "OS"))
      os_items = Map.new(os_card.items, &{&1.label, &1.value})
      assert os_items["OS family"] == "Linux"
      assert os_items["OS name"] == "Ubuntu"
      assert os_items["Version range"] == "22.04-24.04"
      assert os_items["Confidence"] == "0.875"

      ssh_card = Enum.find(rows, &(&1.protocol == "Recog SSH"))
      ssh_items = Map.new(ssh_card.items, &{&1.label, &1.value})
      assert ssh_items["Product"] == "OpenSSH"
      assert ssh_items["Version"] == "9.6"
      assert ssh_items["OS family"] == "Linux"
    end

    test "omits empty TCP/TLS/HTTP and zero-confidence OS shell cards" do
      row = %{
        "metadata" => %{
          "passive_fingerprint" => %{
            "source" => "passive-netprobe",
            "interface" => "eth0",
            "tcp" => %{"source" => "passive-netprobe", "interface" => "eth0"},
            "tls" => %{"source" => "passive-netprobe"},
            "http" => %{"source" => "passive-netprobe"},
            "os" => %{"confidence" => 0.0}
          }
        }
      }

      assert Fingerprints.passive_fingerprint_rows(row) == []
    end
  end

  describe "dpi_rows/1" do
    test "renders gnmi.candidate as gNMI Candidate and includes extra protocols without duplicates" do
      row = %{
        "metadata" => %{
          "dpi.source" => "passive-netprobe",
          "dpi.tls.count" => "2",
          "dpi.gnmi.candidate.count" => "5",
          "dpi.custom.proto.count" => "1",
          "dpi" => %{
            "tls" => %{"count" => 2, "confidence" => 0.9},
            "gnmi.candidate" => %{"count" => 5, "confidence" => 0.75},
            "custom.proto" => %{"count" => 1}
          }
        }
      }

      rows = Fingerprints.dpi_rows(row)
      labels = Enum.map(rows, & &1.protocol)

      assert labels == ["TLS", "gNMI Candidate", "Custom Proto"]
      assert Enum.uniq(labels) == labels
    end
  end

  describe "network_visibility_section/1 upgraded panels" do
    test "renders classification decision chain, >9 DPI protocols with Find peers links, OS disagreement, JA4/HASSH, Recog table, and DHCP randomized-MAC warning" do
      dpi_entries =
        Map.new(
          ~w(http1 http2 tls dns ssh ftp quic mqtt bittorrent gnmi.candidate rtsp_onvif modbus_tcp),
          fn proto ->
            {proto,
             %{
               "count" => 3,
               "confidence" => 0.92,
               "source" => "passive-netprobe",
               "interface" => "vmbr0",
               "last_observed_at" => "2026-12-30T10:00:00Z"
             }}
          end
        )

      device_row = %{
        "uid" => "dev-synthetic-02",
        "mac" => "02:00:00:11:22:33",
        "metadata" => %{
          "classification_chain" => %{
            "rule_pack_id" => "serviceradar-passive-default",
            "rule_pack_version" => "2026.1",
            "confidence_tier" => "high",
            "winning_family" => "ot_identity",
            "winning_rule_id" => "rulepack-ot-modbus-001",
            "signals" => [
              %{
                "family" => "ot_identity",
                "signal" => "dpi.modbus_tcp",
                "value" => "present",
                "authority_weight" => 0.95,
                "confidence" => 0.94,
                "selected" => true,
                "source_agent_id" => "agent-pve-01",
                "interface" => "vmbr0"
              },
              %{
                "family" => "tcp_p0f",
                "signal" => "passive_fingerprint.tcp.os_family",
                "value" => "Linux",
                "authority_weight" => 0.45,
                "confidence" => 0.80,
                "selected" => false,
                "source_agent_id" => "agent-pve-01",
                "interface" => "vmbr0"
              }
            ]
          },
          "dpi" => dpi_entries,
          "passive_fingerprint" => %{
            "source" => "passive-netprobe",
            "os" => %{
              "family" => "Linux",
              "name" => "Ubuntu",
              "version_range" => "22.04-24.04",
              "confidence" => 0.85,
              "agreement_count" => 1,
              "disagreement" => true
            },
            "tls" => %{"ja4" => "t13d0000h2_000000000001_000000000002"},
            "ssh" => %{"hassh" => "0123456789abcdef0123456789abcdef"},
            "recog" => %{
              "ssh" => %{"product" => "OpenSSH", "version" => "9.6", "os_family" => "Linux"}
            },
            "dhcp" => %{
              "hostname" => "sensor-box-01",
              "vendor_class" => "udhcp 1.35.0",
              "message_type" => "DHCPREQUEST",
              "parameter_request_list" => "1,3,6,15,28",
              "mac_randomized" => true
            }
          }
        }
      }

      html = render_component(&VisibilityComponents.network_visibility_section/1, device_row: device_row)

      assert html =~ "classification-decision-chain"
      assert html =~ "Tier: high"
      assert html =~ "Winner: ot_identity"
      assert html =~ "rulepack-ot-modbus-001"
      assert html =~ "95%"
      assert html =~ "Winning"
      assert html =~ "Corroborating"

      assert html =~ "dpi-protocols-table"
      assert html =~ "DPI (12)"
      assert html =~ "gnmi.candidate"
      assert html =~ "rtsp_onvif"
      assert html =~ "modbus_tcp"
      assert html =~ "Find peers"
      assert html =~ "dpi_protocol%3Amodbus_tcp"

      assert html =~ "passive-os-ensemble"
      assert html =~ "Disagreement"
      assert html =~ "ja4%3At13d0000h2_000000000001_000000000002"
      assert html =~ "hassh%3A0123456789abcdef0123456789abcdef"

      assert html =~ "passive-recog-table"
      assert html =~ "OpenSSH"

      assert html =~ "dhcp-identity-card"
      assert html =~ "sensor-box-01"
      assert html =~ "udhcp 1.35.0"
      assert html =~ "Randomized MAC"
    end
  end
end
