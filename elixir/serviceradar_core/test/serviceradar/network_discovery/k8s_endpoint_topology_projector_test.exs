defmodule ServiceRadar.NetworkDiscovery.K8sEndpointTopologyProjectorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.K8sEndpointTopologyProjector, as: Projector

  test "groups multiple ports for the same {cluster_id, ip} and keeps the latest observed_at" do
    rows = [
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.10",
        observed_at: ~U[2026-10-01 10:00:00.500000Z],
        endpoint_targets: [
          %{"node_name" => "worker-01.example.test", "ready" => true}
        ]
      },
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.10",
        observed_at: ~U[2026-10-01 10:05:12.900000Z],
        endpoint_targets: [
          %{"node_name" => "worker-01.example.test", "ready" => true}
        ]
      }
    ]

    assert [
             %{
               cluster_id: "cluster-a",
               ip: "198.51.100.10",
               node_name: "worker-01.example.test",
               observed_at: "2026-10-01T10:05:12Z"
             }
           ] = Projector.plan_endpoint_node_mappings(rows)
  end

  test "prefers ready targets when boolean ready flags are present and falls back otherwise" do
    rows = [
      # One ready node and one not-ready node -> resolves to the single ready node.
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.11",
        observed_at: ~U[2026-10-01 10:00:00Z],
        endpoint_targets: [
          %{"node_name" => "worker-01.example.test", "ready" => true},
          %{"node_name" => "worker-02.example.test", "ready" => false}
        ]
      },
      # Boolean ready flags present, all false -> skipped (does not fall back).
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.12",
        observed_at: ~U[2026-10-01 10:00:00Z],
        endpoint_targets: [
          %{"node_name" => "worker-01.example.test", "ready" => false}
        ]
      },
      # No boolean ready flags present -> falls back to all entries.
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.13",
        observed_at: ~U[2026-10-01 10:00:00Z],
        endpoint_targets: [
          %{"node_name" => "worker-03.example.test"}
        ]
      }
    ]

    assert [
             %{ip: "198.51.100.11", node_name: "worker-01.example.test"},
             %{ip: "198.51.100.13", node_name: "worker-03.example.test"}
           ] = Projector.plan_endpoint_node_mappings(rows)
  end

  test "excludes multi-node services and blank node names" do
    rows = [
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.20",
        observed_at: ~U[2026-10-01 10:00:00Z],
        endpoint_targets: [
          %{"node_name" => "worker-01.example.test", "ready" => true},
          %{"node_name" => "worker-02.example.test", "ready" => true}
        ]
      },
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.21",
        observed_at: ~U[2026-10-01 10:00:00Z],
        endpoint_targets: [
          %{"node_name" => "   ", "ready" => true},
          %{"pod_name" => "pod-no-node", "ready" => true}
        ]
      }
    ]

    assert [] = Projector.plan_endpoint_node_mappings(rows)
  end

  test "disambiguates identical node names across clusters using cluster_id and internal_ip" do
    candidates = [
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.30",
        node_name: "worker-01",
        observed_at: "2026-10-01T10:00:00Z"
      },
      %{
        cluster_id: "cluster-b",
        ip: "203.0.113.30",
        node_name: "worker-01",
        observed_at: "2026-10-01T10:01:00Z"
      }
    ]

    node_ips = %{
      {"cluster-a", "worker-01"} => "192.0.2.10",
      {"cluster-b", "worker-01"} => "192.0.2.20"
    }

    device_uids = %{
      "192.0.2.10" => "sr:host-a",
      "192.0.2.20" => "sr:host-b",
      "198.51.100.30" => "sr:vip-a",
      "203.0.113.30" => "sr:vip-b"
    }

    assert [
             %{
               guest_device_id: "sr:vip-a",
               host_device_id: "sr:host-a",
               observed_at: "2026-10-01T10:00:00Z",
               ingestor: "k8s_public_endpoints_v1",
               protocol: "k8s_inventory"
             },
             %{
               guest_device_id: "sr:vip-b",
               host_device_id: "sr:host-b",
               observed_at: "2026-10-01T10:01:00Z",
               ingestor: "k8s_public_endpoints_v1",
               protocol: "k8s_inventory"
             }
           ] = Projector.resolve_links(candidates, node_ips, device_uids)
  end

  test "skips self-links, unresolved identities, and conflicting hosts for one guest" do
    candidates = [
      # Self-link: VIP resolves to the same device as the node.
      %{
        cluster_id: "cluster-a",
        ip: "192.0.2.10",
        node_name: "worker-01",
        observed_at: "2026-10-01T10:00:00Z"
      },
      # Missing node internal IP for cluster-b.
      %{
        cluster_id: "cluster-b",
        ip: "198.51.100.40",
        node_name: "worker-missing",
        observed_at: "2026-10-01T10:00:00Z"
      },
      # Same guest resolves to two different hosts -> ambiguous, skip both.
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.50",
        node_name: "worker-01",
        observed_at: "2026-10-01T10:00:00Z"
      },
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.51",
        node_name: "worker-02",
        observed_at: "2026-10-01T10:02:00Z"
      },
      # Same guest agrees on one host across two VIPs -> keeps newest timestamp.
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.60",
        node_name: "worker-01",
        observed_at: "2026-10-01T10:00:00Z"
      },
      %{
        cluster_id: "cluster-a",
        ip: "198.51.100.61",
        node_name: "worker-01",
        observed_at: "2026-10-01T10:03:00Z"
      }
    ]

    node_ips = %{
      {"cluster-a", "worker-01"} => "192.0.2.10",
      {"cluster-a", "worker-02"} => "192.0.2.11"
    }

    device_uids = %{
      "192.0.2.10" => "sr:host-1",
      "192.0.2.11" => "sr:host-2",
      "198.51.100.40" => "sr:vip-unmapped",
      "198.51.100.50" => "sr:vip-conflict",
      "198.51.100.51" => "sr:vip-conflict",
      "198.51.100.60" => "sr:vip-agreed",
      "198.51.100.61" => "sr:vip-agreed"
    }

    assert [
             %{
               guest_device_id: "sr:vip-agreed",
               host_device_id: "sr:host-1",
               observed_at: "2026-10-01T10:03:00Z"
             }
           ] = Projector.resolve_links(candidates, node_ips, device_uids)
  end

  test "stale_edges returns only projections missing from desired_links" do
    existing = [
      %{
        "uid" => "0x1",
        "source" => [%{"id" => "sr:vip-keep"}],
        "target" => [%{"id" => "sr:host-1"}],
        "observed_at" => "2026-10-01T10:00:00Z"
      },
      %{
        "uid" => "0x2",
        "source" => [%{"id" => "sr:vip-stale"}],
        "target" => [%{"id" => "sr:host-1"}],
        "observed_at" => "2026-10-01T09:00:00Z"
      },
      %{
        "uid" => "0x3",
        "source" => [%{"id" => "sr:vip-keep"}],
        "target" => [%{"id" => "sr:host-old"}],
        "observed_at" => "2026-10-01T08:00:00Z"
      }
    ]

    desired = [
      %{
        guest_device_id: "sr:vip-keep",
        host_device_id: "sr:host-1",
        observed_at: "2026-10-01T10:05:00Z"
      }
    ]

    stale = Projector.stale_edges(existing, desired)
    assert Enum.map(stale, & &1["uid"]) == ["0x2", "0x3"]
  end

  test "schedule/0 is a safe no-op when Dgraph is not configured" do
    previous_url = System.get_env("DGRAPH_URL")
    previous_host = System.get_env("DGRAPH_HOST")
    previous_app_url = Application.get_env(:serviceradar_core, :dgraph_url)
    previous_app_host = Application.get_env(:serviceradar_core, :dgraph_host)

    System.delete_env("DGRAPH_URL")
    System.delete_env("DGRAPH_HOST")
    Application.delete_env(:serviceradar_core, :dgraph_url)
    Application.delete_env(:serviceradar_core, :dgraph_host)

    try do
      assert :ok = Projector.schedule()
      assert :ok = Projector.project_all()
    after
      if previous_url, do: System.put_env("DGRAPH_URL", previous_url)
      if previous_host, do: System.put_env("DGRAPH_HOST", previous_host)

      if previous_app_url,
        do: Application.put_env(:serviceradar_core, :dgraph_url, previous_app_url)

      if previous_app_host,
        do: Application.put_env(:serviceradar_core, :dgraph_host, previous_app_host)
    end
  end
end
