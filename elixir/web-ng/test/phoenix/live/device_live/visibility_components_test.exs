defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponentsTest do
  use ExUnit.Case, async: true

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
end
