defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScopeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScope

  @moduletag :db_free

  test "build_from_candidates collects manual, BMP, device-tag ASNs and global IPs/CIDRs only from egress interfaces" do
    candidates = %{
      devices: [
        %{
          uid: "sr:fw-1",
          tags: %{"internet_egress" => "true", "egress_upstream_asn" => "64510"}
        },
        %{
          uid: "sr:srv-1",
          tags: %{"internet_egress" => "false", "egress_upstream_asn" => "64598"}
        }
      ],
      interfaces: [
        %{
          device_id: "sr:rtr-1",
          interface_uid: "if-1",
          ip_addresses: ["198.51.100.10/24", "2001:db8:1::5/64", "10.0.0.1/24", "fe80::1/64"],
          metadata: %{"ip_cidrs" => "203.0.113.7/30"}
        },
        %{
          device_id: "sr:rtr-1",
          interface_uid: "if-non-egress",
          ip_addresses: ["192.0.2.10/24"],
          metadata: %{"ip_cidrs" => "192.0.2.11/32"}
        },
        %{
          device_id: "sr:rtr-2",
          interface_uid: "if-bmp-only",
          ip_addresses: ["203.0.113.17/30"],
          metadata: %{}
        },
        %{
          device_id: "sr:fw-1",
          interface_uid: "wan0",
          ip_addresses: ["198.51.100.42/30", "10.1.0.1/24"],
          metadata: %{}
        },
        %{
          device_id: "sr:srv-1",
          interface_uid: "eth0",
          ip_addresses: ["192.0.2.50/24"],
          metadata: %{}
        },
        %{
          device_id: "sr:rtr-3",
          interface_uid: "if-ambiguous-bmp",
          ip_addresses: ["192.0.2.99/24"],
          metadata: %{}
        }
      ],
      interface_settings: [
        %{
          device_id: "sr:rtr-1",
          interface_uid: "if-1",
          internet_egress: true,
          egress_upstream_asn: 64_500
        },
        %{
          device_id: "sr:rtr-1",
          interface_uid: "if-non-egress",
          internet_egress: false,
          egress_upstream_asn: 64_597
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
          device_uid: "sr:rtr-2",
          interface_uid: "if-bmp-only",
          peer_asn: 64_502,
          interface_join_status: "matched"
        },
        %{
          device_uid: "sr:rtr-3",
          interface_uid: "if-ambiguous-bmp",
          peer_asn: 64_599,
          interface_join_status: "ambiguous"
        }
      ]
    }

    scope = EgressScope.build_from_candidates(candidates)

    assert scope.asns == [64_500, 64_501, 64_502, 64_510]

    assert scope.prefixes == [
             "198.51.100.0/24",
             "198.51.100.40/30",
             "2001:db8:1::/64",
             "203.0.113.16/30",
             "203.0.113.4/30"
           ]

    assert scope.addresses == [
             "198.51.100.10",
             "198.51.100.42",
             "2001:db8:1::5",
             "203.0.113.17",
             "203.0.113.7"
           ]

    assert scope.devices_by_asn == %{
             64_500 => ["sr:rtr-1"],
             64_501 => ["sr:rtr-1"],
             64_502 => ["sr:rtr-2"],
             64_510 => ["sr:fw-1"]
           }

    assert scope.devices_by_prefix == %{
             "198.51.100.0/24" => ["sr:rtr-1"],
             "198.51.100.40/30" => ["sr:fw-1"],
             "2001:db8:1::/64" => ["sr:rtr-1"],
             "203.0.113.16/30" => ["sr:rtr-2"],
             "203.0.113.4/30" => ["sr:rtr-1"]
           }
  end

  test "build_from_candidates collects Dgraph EGRESSES_TO/BORDER_HANDOFF ASNs and ignores Dgraph INTERFACE_PREFIX edges" do
    candidates = %{
      devices: [],
      interfaces: [
        %{
          device_id: "sr:cnpg-egress",
          interface_uid: "if-wan",
          ip_addresses: ["203.0.113.10/30"],
          metadata: %{}
        },
        %{
          device_id: "sr:cnpg-egress",
          interface_uid: "if-dmz",
          ip_addresses: ["203.0.113.65/26"],
          metadata: %{}
        }
      ],
      interface_settings: [
        %{
          device_id: "sr:cnpg-egress",
          interface_uid: "if-wan",
          internet_egress: true,
          egress_upstream_asn: nil
        }
      ],
      bmp_sessions: [],
      graph_topology: %{
        "egress_devices" => [
          %{"id" => "sr:srv-1"},
          %{"id" => "sr:rtr-egress"},
          %{"id" => "sr:rtr-border"},
          %{"id" => "sr:cnpg-egress"}
        ],
        "external_nodes" => [
          %{"id" => "asn:64505", "kind" => "ASN", "asn" => 64_505},
          %{"id" => "asn:64599", "kind" => "ASN", "asn" => 64_599},
          %{"id" => "transit:192.0.2.1", "kind" => "TransitRouter"},
          %{"id" => "192.0.2.0/24", "kind" => "Prefix"},
          %{"id" => "198.51.100.128/25", "kind" => "Prefix"},
          %{"id" => "203.0.113.128/25", "kind" => "Prefix"},
          %{"id" => "203.0.113.64/26", "kind" => "Prefix"}
        ],
        "edges" => [
          %{"kind" => "INTERFACE_PREFIX", "src_id" => "sr:srv-1", "dst_id" => "192.0.2.0/24"},
          %{
            "kind" => "INTERFACE_PREFIX",
            "src_id" => "sr:rtr-egress",
            "dst_id" => "198.51.100.128/25"
          },
          %{"kind" => "EGRESSES_TO", "src_id" => "sr:rtr-egress", "dst_id" => "asn:64505"},
          %{
            "kind" => "BORDER_HANDOFF",
            "src_id" => "sr:rtr-border",
            "dst_id" => "transit:192.0.2.1",
            "border_asn" => 64_506
          },
          %{"kind" => "BORDER_HANDOFF", "src_id" => "transit:192.0.2.1", "dst_id" => "asn:64599"},
          %{
            "kind" => "INTERFACE_PREFIX",
            "src_id" => "sr:rtr-border",
            "dst_id" => "203.0.113.128/25"
          },
          %{
            "kind" => "INTERFACE_PREFIX",
            "src_id" => "sr:cnpg-egress",
            "dst_id" => "203.0.113.64/26"
          }
        ]
      }
    }

    scope = EgressScope.build_from_candidates(candidates)

    assert scope.asns == [64_505, 64_506]

    assert scope.devices_by_asn == %{
             64_505 => ["sr:rtr-egress"],
             64_506 => ["sr:rtr-border"]
           }

    assert scope.prefixes == ["203.0.113.8/30"]
    assert scope.addresses == ["203.0.113.10"]
    assert scope.devices_by_prefix == %{"203.0.113.8/30" => ["sr:cnpg-egress"]}
  end

  test "load/1 logs and returns :egress_scope_unavailable when Repo is unavailable or loader fails" do
    repo_log =
      capture_log(fn ->
        assert {:error, :egress_scope_unavailable} = EgressScope.load()
      end)

    assert repo_log =~ "EgressScope CNPG load failed"

    error_log =
      capture_log(fn ->
        assert {:error, :egress_scope_unavailable} =
                 EgressScope.load(scope_loader: fn -> {:error, :db_down} end)
      end)

    assert error_log =~ "EgressScope loader failed"

    raise_log =
      capture_log(fn ->
        assert {:error, :egress_scope_unavailable} =
                 EgressScope.load(scope_loader: fn -> raise "boom" end)
      end)

    assert raise_log =~ "EgressScope loader raised"

    assert {:ok, %{asns: [64_500]}} =
             EgressScope.load(scope_loader: fn -> %{asns: [64_500]} end)
  end

  test "normalize caps scope lists at 64 entries by default and preserves all entries when cap: :infinity" do
    raw = %{
      asns: Enum.to_list(64_500..64_600),
      prefixes: Enum.map(1..80, &"198.51.100.#{&1}/32"),
      addresses: Enum.map(1..80, &"198.51.100.#{&1}")
    }

    scope = EgressScope.normalize(raw)

    assert length(scope.asns) == 64
    assert length(scope.prefixes) == 64
    assert length(scope.addresses) == 64

    uncapped = EgressScope.normalize(raw, cap: :infinity)
    assert length(uncapped.asns) == 101
    assert length(uncapped.prefixes) == 80
    assert length(uncapped.addresses) == 80

    assert {:ok, loaded_uncapped} =
             EgressScope.load(scope_loader: fn -> {:ok, raw} end, cap: :infinity)

    assert length(loaded_uncapped.asns) == 101
    assert length(loaded_uncapped.addresses) == 80
  end
end
