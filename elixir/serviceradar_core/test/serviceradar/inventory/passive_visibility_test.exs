defmodule ServiceRadar.Inventory.PassiveVisibilityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DevicePassiveBaseline
  alias ServiceRadar.Inventory.PassiveVisibility

  @tag :visibility
  test "build_device_visibility_payload enriches protocols, redacts forbidden fields, and flags randomized MAC" do
    device = %{
      uid: "dev-synthetic-01",
      partition: "lab-a",
      type: "IOT",
      type_id: 7,
      mac: "02:00:5e:00:53:44",
      os: %{"passive_fingerprint" => %{"family" => "Linux"}},
      metadata: %{
        "classification_source" => "rule_pack",
        "classification_rule_id" => "ot-modbus-server-plc",
        "classification_confidence" => 88,
        "classification_reason" => "rule_pack:2026.12.1:ot-modbus-server-plc",
        "payload" => "secret-raw-bytes",
        "dns_query" => "private.internal.example",
        "classification_chain" => %{
          "rule_pack_id" => "serviceradar-passive-default",
          "rule_pack_version" => "2026.12.1",
          "confidence_tier" => "high",
          "winning_family" => "ot_identity",
          "winning_rule_id" => "ot-modbus-server-plc",
          "signals" =>
            Enum.map(1..25, fn idx -> %{"family" => "fam_#{idx}", "signal" => "s_#{idx}"} end)
        },
        "dpi" => %{
          "modbus_tcp" => %{
            "count" => 12,
            "confidence" => 0.94,
            "last_observed_at" => "2026-12-30T10:00:00Z",
            "source" => "passive-netprobe",
            "interface" => "vmbr0",
            "uri" => "/internal/secret?token=abc"
          },
          "gnmi.candidate" => %{
            "count" => 3,
            "confidence" => 0.72,
            "last_observed_at" => "2026-12-30T10:05:00Z"
          },
          "future_proto_x" => %{
            "count" => 1,
            "confidence" => 0.55
          }
        },
        "passive_fingerprint" => %{
          "tls" => %{
            "ja4" => "t13d0000h2_000000000001_000000000002",
            "sni_redacted" => "<present>"
          },
          "ssh" => %{
            "hassh" => "0123456789abcdef0123456789abcdef",
            "hassh_server" => "fedcba9876543210fedcba9876543210"
          },
          "http" => %{"server" => "nginx", "request_uri" => "/admin?secret=1"},
          "dhcp" => %{"hostname" => "plc-synth-01", "vendor_class" => "AcmePLC"}
        }
      }
    }

    payload = PassiveVisibility.build_device_visibility_payload(device)

    assert payload["device_uid"] == "dev-synthetic-01"
    assert payload["partition"] == "lab-a"
    assert length(payload["classification_chain"]["signals"]) == 20

    protocols = Map.new(payload["dpi_protocols"], &{&1["protocol"], &1})
    assert protocols["modbus_tcp"]["category"] == "ot_ics"
    assert protocols["modbus_tcp"]["drilldown_query"] == "in:devices dpi_protocol:modbus_tcp"
    assert protocols["gnmi.candidate"]["category"] == "management"

    assert protocols["gnmi.candidate"]["drilldown_query"] ==
             "in:devices dpi_protocol:gnmi.candidate"

    assert protocols["future_proto_x"]["category"] == "other"
    refute Map.has_key?(protocols["modbus_tcp"], "uri")

    pf = payload["passive_fingerprint"]
    assert pf["tls"]["ja4"] == "t13d0000h2_000000000001_000000000002"
    refute Map.has_key?(pf["tls"], "ja4s")
    assert pf["ssh"]["hassh"] == "0123456789abcdef0123456789abcdef"
    assert pf["dhcp"]["hostname"] == "plc-synth-01"
    assert pf["dhcp"]["vendor_class"] == "AcmePLC"
    assert pf["dhcp"]["mac_randomized"] == true
    refute Map.has_key?(pf["http"], "request_uri")

    assert [%{"source" => "passive-netprobe", "interface" => "vmbr0"}] = payload["sensors"]
  end

  @tag :visibility
  test "classify_interface_kind groups hypervisor bridges, bonds, vlans, and physical NICs" do
    assert PassiveVisibility.classify_interface_kind("vmbr0") == "bridge"
    assert PassiveVisibility.classify_interface_kind("br-lan") == "bridge"
    assert PassiveVisibility.classify_interface_kind("virbr0") == "bridge"
    assert PassiveVisibility.classify_interface_kind("bond0") == "bond"
    assert PassiveVisibility.classify_interface_kind("ens18.100") == "vlan"
    assert PassiveVisibility.classify_interface_kind("vlan20") == "vlan"
    assert PassiveVisibility.classify_interface_kind("ens18") == "physical"
    assert PassiveVisibility.classify_interface_kind("eth0") == "physical"
    assert PassiveVisibility.classify_interface_kind("wg0") == "other"
  end

  @tag :visibility
  test "build_context clamps pagination and rejects invalid partition or time window" do
    assert {:ok, ctx} =
             PassiveVisibility.build_context(%{},
               partition: "edge-01",
               time: "24h",
               limit: 999,
               offset: -5
             )

    assert ctx.partition == "edge-01"
    assert ctx.time_window == "24h"
    assert ctx.limit == 200
    assert ctx.offset == 0

    assert {:error, {:invalid, _}} =
             PassiveVisibility.build_context(%{}, partition: "bad partition!")

    assert {:error, {:invalid, _}} = PassiveVisibility.build_context(%{}, time: "99y")
  end

  @tag :visibility
  test "DevicePassiveBaseline normalizes and caps observed_protocols at 128" do
    raw =
      ["TLS", "gnmi.candidate", "..bad", "tls"] ++
        Enum.map(1..150, &"proto_#{String.pad_leading(Integer.to_string(&1), 3, "0")}")

    normalized = DevicePassiveBaseline.normalize_observed_protocols(raw)
    assert length(normalized) == 128
    assert "gnmi.candidate" in normalized
    refute "..bad" in normalized
    assert normalized == Enum.sort(Enum.uniq(normalized))
  end
end
