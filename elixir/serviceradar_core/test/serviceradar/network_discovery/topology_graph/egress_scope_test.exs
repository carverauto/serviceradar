defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScopeTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScope

  @moduletag :db_free

  test "build_from_candidates collects manual, BMP, device-tag ASNs and global IPs/CIDRs while skipping private/ambiguous entries" do
    candidates = %{
      devices: [
        %{
          uid: "sr:fw-1",
          tags: %{"internet_egress" => "true", "egress_upstream_asn" => "64510"}
        }
      ],
      interfaces: [
        %{
          device_id: "sr:rtr-1",
          interface_uid: "if-1",
          ip_addresses: ["198.51.100.10/24", "2001:db8:1::5/64", "10.0.0.1/24", "fe80::1/64"],
          metadata: %{"ip_cidrs" => "203.0.113.7/30"}
        }
      ],
      interface_settings: [
        %{
          device_id: "sr:rtr-1",
          interface_uid: "if-1",
          internet_egress: true,
          egress_upstream_asn: 64_500
        }
      ],
      bmp_sessions: [
        %{
          device_uid: "sr:rtr-1",
          interface_uid: "if-1",
          peer_asn: 64_501,
          interface_join_status: "matched"
        },
        %{
          device_uid: "sr:rtr-1",
          interface_uid: "if-1",
          peer_asn: 64_599,
          interface_join_status: "ambiguous"
        }
      ]
    }

    scope = EgressScope.build_from_candidates(candidates)

    assert scope.asns == [64_500, 64_501, 64_510]
    assert scope.prefixes == ["198.51.100.0/24", "2001:db8:1::/64", "203.0.113.4/30"]
    assert scope.addresses == ["198.51.100.10", "2001:db8:1::5", "203.0.113.7"]

    assert scope.devices_by_asn == %{
             64_500 => ["sr:rtr-1"],
             64_501 => ["sr:rtr-1"],
             64_510 => ["sr:fw-1"]
           }

    assert scope.devices_by_prefix == %{
             "198.51.100.0/24" => ["sr:rtr-1"],
             "2001:db8:1::/64" => ["sr:rtr-1"],
             "203.0.113.4/30" => ["sr:rtr-1"]
           }
  end

  test "normalize caps scope lists at 64 entries and deduplicates deterministically" do
    scope =
      EgressScope.normalize(%{
        asns: Enum.to_list(64_500..64_600),
        prefixes: Enum.map(1..80, &"198.51.100.#{&1}/32"),
        addresses: Enum.map(1..80, &"198.51.100.#{&1}")
      })

    assert length(scope.asns) == 64
    assert length(scope.prefixes) == 64
    assert length(scope.addresses) == 64
  end
end
