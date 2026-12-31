defmodule ServiceRadar.Inventory.DpiPayloadTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DpiPayload

  @tag :visibility
  test "normalizes flat DPI metadata into nested protocol payloads" do
    metadata =
      DpiPayload.enrich_metadata(%{
        "dpi.source" => "passive-netprobe",
        "dpi.protocol" => "dns",
        "dpi.dns.count" => "1",
        "dpi.dns.confidence" => "0.920",
        "dpi.dns.last_observed_at" => "2026-05-27T14:30:01Z",
        "dpi.ftp.count" => 2,
        "dpi.ftp.confidence" => 0.75,
        "dpi.ftp.last_observed_at" => "2026-05-27T14:31:02Z"
      })

    assert metadata["dpi"]["dns"] == %{
             "count" => 1,
             "confidence" => 0.92,
             "last_observed_at" => "2026-05-27T14:30:01Z"
           }

    assert metadata["dpi"]["ftp"] == %{
             "count" => 2,
             "confidence" => 0.75,
             "last_observed_at" => "2026-05-27T14:31:02Z"
           }
  end

  @tag :visibility
  test "parses dotted protocol names and preserves existing nested protocols" do
    metadata =
      DpiPayload.enrich_metadata(%{
        "dpi" => %{
          "dns" => %{
            "count" => 4,
            "confidence" => 0.9,
            "last_observed_at" => "2026-05-27T14:00:00Z"
          }
        },
        "dpi.source" => "passive-netprobe",
        "dpi.protocol" => "gnmi.candidate",
        "dpi.observed_at" => "2026-05-27T14:35:00Z",
        "dpi.gnmi.candidate.count" => "3",
        "dpi.gnmi.candidate.confidence" => "0.650",
        "dpi.gnmi.candidate.last_observed_at" => "2026-05-27T14:35:00Z"
      })

    assert metadata["dpi"]["dns"] == %{
             "count" => 4,
             "confidence" => 0.9,
             "last_observed_at" => "2026-05-27T14:00:00Z"
           }

    assert metadata["dpi"]["gnmi.candidate"] == %{
             "count" => 3,
             "confidence" => 0.65,
             "last_observed_at" => "2026-05-27T14:35:00Z"
           }

    refute Map.has_key?(metadata["dpi"], "gnmi")
  end

  @tag :visibility
  test "parses extended trailing suffixes, accepts arbitrary valid keys, and drops invalid keys" do
    metadata =
      DpiPayload.enrich_metadata(%{
        "dpi" => %{
          "bad key!" => %{"count" => 99},
          "custom_proto.v2" => %{"count" => 2}
        },
        "dpi.source" => "passive-netprobe",
        "dpi.interface" => "vmbr0",
        "dpi.profile_id" => "prof-1",
        "dpi.modbus_tcp.count" => "5",
        "dpi.modbus_tcp.confidence" => "0.95",
        "dpi.modbus_tcp.first_observed_at" => "2026-12-30T08:00:00Z",
        "dpi.modbus_tcp.last_observed_at" => "2026-12-30T09:00:00Z",
        "dpi.modbus_tcp.source" => "passive-netprobe",
        "dpi.modbus_tcp.interface" => "vmbr0",
        "dpi.modbus_tcp.profile_id" => "prof-1",
        "dpi.modbus_tcp.category" => "ot_ics"
      })

    assert metadata["dpi"]["modbus_tcp"] == %{
             "count" => 5,
             "confidence" => 0.95,
             "first_observed_at" => "2026-12-30T08:00:00Z",
             "last_observed_at" => "2026-12-30T09:00:00Z",
             "source" => "passive-netprobe",
             "interface" => "vmbr0",
             "profile_id" => "prof-1",
             "category" => "ot_ics"
           }

    assert metadata["dpi"]["custom_proto.v2"]["count"] == 2
    refute Map.has_key?(metadata["dpi"], "bad key!")
  end
end
