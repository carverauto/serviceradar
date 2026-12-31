defmodule ServiceRadar.Inventory.PassiveFingerprintPayloadTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.PassiveFingerprintPayload

  @tag :visibility
  test "normalizes flat TCP bridge metadata into nested metadata and OCSF os payloads" do
    metadata = %{
      "passive_fingerprint.source" => "passive-netprobe",
      "passive_fingerprint.profile_id" => "profile-1",
      "passive_fingerprint.profile_name" => "Linux Hosts",
      "passive_fingerprint.interface" => "eth0",
      "passive_fingerprint.observed_at" => "2026-05-27T12:00:00Z",
      "passive_fingerprint.tcp.signature" => "64240:64:1:60:M1460,S,T,N,W7",
      "passive_fingerprint.tcp.os_family" => "linux",
      "passive_fingerprint.tcp.os_name" => "Linux 5.x",
      "passive_fingerprint.tcp.confidence" => "0.92"
    }

    enriched = PassiveFingerprintPayload.enrich_metadata(metadata)
    tcp = enriched["passive_fingerprint"]["tcp"]

    assert tcp["p0f_signature"] == "64240:64:1:60:M1460,S,T,N,W7"
    assert tcp["signature"] == "64240:64:1:60:M1460,S,T,N,W7"
    assert tcp["os_family"] == "linux"
    assert tcp["os_name"] == "Linux 5.x"
    assert tcp["confidence"] == 0.92
    assert tcp["source"] == "passive-netprobe"
    assert tcp["profile_name"] == "Linux Hosts"
    assert tcp["interface"] == "eth0"
    assert tcp["observed_at"] == "2026-05-27T12:00:00Z"

    os = PassiveFingerprintPayload.enrich_os(%{}, enriched)

    assert os["passive_fingerprint"] == %{
             "family" => "linux",
             "version" => "Linux 5.x",
             "confidence" => 0.92,
             "source" => "serviceradar-license-clean",
             "observed_at" => "2026-05-27T12:00:00Z"
           }
  end

  @tag :visibility
  test "preserves nested future protocol payloads while adding known protocols" do
    metadata = %{
      "passive_fingerprint" => %{
        "future_protocol" => %{"signature" => "kept"},
        "tls" => %{"ja4" => "t13d1516h2_8daaf6152771_b0da82dd1658"}
      },
      "passive_fingerprint.http.server" => "apache"
    }

    enriched = PassiveFingerprintPayload.enrich_metadata(metadata)

    assert enriched["passive_fingerprint"]["future_protocol"] == %{"signature" => "kept"}
    assert enriched["passive_fingerprint"]["tls"]["ja4"] == "t13d1516h2_8daaf6152771_b0da82dd1658"
    assert enriched["passive_fingerprint"]["http"]["server"] == "apache"
  end

  @tag :visibility
  test "marks observed protocols when payload fields are redacted to empty values" do
    metadata = %{
      "passive_fingerprint" => %{
        "tls" => %{}
      },
      "passive_fingerprint.http.server" => " "
    }

    enriched = PassiveFingerprintPayload.enrich_metadata(metadata)

    assert enriched["passive_fingerprint"]["tls"] == %{"observed" => true}
    assert enriched["passive_fingerprint"]["http"] == %{"observed" => true}
    refute Map.has_key?(enriched["passive_fingerprint"], "tcp")
  end

  @tag :visibility
  test "keeps sparse OS evidence when only family is observed" do
    metadata = %{
      "passive_fingerprint" => %{
        "tcp" => %{"os_family" => "linux"}
      }
    }

    os = PassiveFingerprintPayload.enrich_os(%{}, metadata)

    assert os["passive_fingerprint"] == %{
             "family" => "linux",
             "source" => "serviceradar-license-clean"
           }
  end

  @tag :visibility
  test "normalizes license_clean OS and recog data without emitting empty TCP/TLS/HTTP shells" do
    metadata = %{
      "passive_fingerprint.source" => "passive-netprobe",
      "passive_fingerprint.profile_id" => "profile-2",
      "passive_fingerprint.interface" => "eth0",
      "passive_fingerprint.observed_at" => "2026-06-01T08:15:00Z",
      "passive_fingerprint.protocol" => "license_clean",
      "passive_fingerprint.os.name" => "Ubuntu",
      "passive_fingerprint.os.family" => "Linux",
      "passive_fingerprint.os.version_range" => "22.04-24.04",
      "passive_fingerprint.os.confidence" => "0.875",
      "passive_fingerprint.recog.ssh.product" => "OpenSSH",
      "passive_fingerprint.recog.ssh.version" => "9.6",
      "passive_fingerprint.recog.ssh.os_family" => "Linux",
      "passive_fingerprint.recog.http.product" => "nginx",
      "passive_fingerprint.recog.http.version" => "",
      "passive_fingerprint.recog.http.os_family" => ""
    }

    enriched = PassiveFingerprintPayload.enrich_metadata(metadata)
    pf = enriched["passive_fingerprint"]

    refute Map.has_key?(pf, "tcp")
    refute Map.has_key?(pf, "tls")
    refute Map.has_key?(pf, "http")

    assert pf["os"] == %{
             "name" => "Ubuntu",
             "family" => "Linux",
             "version_range" => "22.04-24.04",
             "confidence" => 0.875,
             "source" => "passive-netprobe",
             "profile_id" => "profile-2",
             "interface" => "eth0",
             "observed_at" => "2026-06-01T08:15:00Z"
           }

    assert pf["recog"] == %{
             "ssh" => %{
               "product" => "OpenSSH",
               "version" => "9.6",
               "os_family" => "Linux"
             },
             "http" => %{
               "product" => "nginx"
             }
           }

    os = PassiveFingerprintPayload.enrich_os(%{}, enriched)

    assert os["passive_fingerprint"] == %{
             "family" => "Linux",
             "name" => "Ubuntu",
             "version_range" => "22.04-24.04",
             "version" => "22.04-24.04",
             "confidence" => 0.875,
             "source" => "serviceradar-license-clean",
             "observed_at" => "2026-06-01T08:15:00Z"
           }
  end

  @tag :visibility
  test "drops empty zero-confidence license_clean OS shells and preserves existing TCP entries" do
    metadata = %{
      "passive_fingerprint" => %{
        "tcp" => %{
          "os_family" => "linux",
          "source" => "passive-netprobe",
          "observed_at" => "2026-05-27T12:00:00Z"
        }
      },
      "passive_fingerprint.source" => "passive-netprobe",
      "passive_fingerprint.observed_at" => "2026-06-01T09:00:00Z",
      "passive_fingerprint.protocol" => "license_clean",
      "passive_fingerprint.os.name" => "",
      "passive_fingerprint.os.family" => "",
      "passive_fingerprint.os.version_range" => "",
      "passive_fingerprint.os.confidence" => "0.000",
      "passive_fingerprint.recog.dns.product" => "BIND"
    }

    enriched = PassiveFingerprintPayload.enrich_metadata(metadata)
    pf = enriched["passive_fingerprint"]

    refute Map.has_key?(pf, "os")
    refute Map.has_key?(pf, "tls")
    refute Map.has_key?(pf, "http")
    assert pf["tcp"]["observed_at"] == "2026-05-27T12:00:00Z"
    assert pf["recog"] == %{"dns" => %{"product" => "BIND"}}
  end

  @tag :visibility
  test "normalizes ssh hassh, ensemble os fields, recog observed_at, and dhcp identity attributes" do
    metadata = %{
      "passive_fingerprint.source" => "passive-netprobe",
      "passive_fingerprint.interface" => "vmbr0",
      "passive_fingerprint.observed_at" => "2026-12-30T10:00:00Z",
      "passive_fingerprint.ssh.hassh" => "0123456789abcdef0123456789abcdef",
      "passive_fingerprint.ssh.hassh_server" => "fedcba9876543210fedcba9876543210",
      "passive_fingerprint.ssh.hassh_match.name" => "OpenSSH",
      "passive_fingerprint.ssh.hassh_match.version_range" => "9.x",
      "passive_fingerprint.os.family" => "Linux",
      "passive_fingerprint.os.name" => "Debian",
      "passive_fingerprint.os.version_range" => "12",
      "passive_fingerprint.os.confidence" => "0.91",
      "passive_fingerprint.os.agreement_count" => "3",
      "passive_fingerprint.os.disagreement" => "false",
      "passive_fingerprint.recog.ssh.product" => "OpenSSH",
      "passive_fingerprint.recog.ssh.observed_at" => "2026-12-30T10:01:00Z",
      "passive_fingerprint.dhcp.hostname" => "sensor-node-01",
      "passive_fingerprint.dhcp.vendor_class" => "LinuxBoot",
      "passive_fingerprint.dhcp.message_type" => "DHCPREQUEST",
      "passive_fingerprint.dhcp.parameter_request_list" => "1,3,6,15,28,121",
      "passive_fingerprint.dhcp.mac_randomized" => "true"
    }

    enriched = PassiveFingerprintPayload.enrich_metadata(metadata)
    pf = enriched["passive_fingerprint"]

    assert pf["ssh"] == %{
             "hassh" => "0123456789abcdef0123456789abcdef",
             "hassh_server" => "fedcba9876543210fedcba9876543210",
             "hassh_match" => %{"name" => "OpenSSH", "version_range" => "9.x"},
             "source" => "passive-netprobe",
             "interface" => "vmbr0",
             "observed_at" => "2026-12-30T10:00:00Z"
           }

    assert pf["os"]["agreement_count"] == 3
    assert pf["os"]["disagreement"] == false
    assert pf["recog"]["ssh"]["observed_at"] == "2026-12-30T10:01:00Z"

    assert pf["dhcp"] == %{
             "hostname" => "sensor-node-01",
             "vendor_class" => "LinuxBoot",
             "message_type" => "DHCPREQUEST",
             "parameter_request_list" => "1,3,6,15,28,121",
             "mac_randomized" => true,
             "source" => "passive-netprobe",
             "interface" => "vmbr0",
             "observed_at" => "2026-12-30T10:00:00Z"
           }

    refute Map.has_key?(pf, "tls")

    os = PassiveFingerprintPayload.enrich_os(%{}, enriched)
    assert os["passive_fingerprint"]["agreement_count"] == 3
    assert os["passive_fingerprint"]["disagreement"] == false
  end
end
