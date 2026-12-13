defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalProjectionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.EventWriter.Processors.HorizonTopology
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalProjection
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.HorizonEgressLookup

  test "normalizes Contract #4 snapshots, deduplicates nodes, and collapses duplicate edges" do
    payload = %{
      "schema_version" => 1,
      "generated_at" => "2026-11-25T00:00:00Z",
      "ttl_secs" => 600,
      "nodes" => [
        %{
          "id" => "transit:192.0.2.1",
          "kind" => "transit_router",
          "asn" => 64_512,
          "ip" => "192.0.2.1",
          "region" => "us-east"
        },
        %{
          "id" => "transit:192.0.2.1",
          "kind" => "TransitRouter",
          "label" => "border-iad-01"
        },
        %{
          "id" => "203.0.113.0/24",
          "kind" => "Prefix",
          "asn" => 64_513,
          "rpki_status" => "valid",
          "rtbh_active" => false
        },
        %{
          "id" => "ixp:501",
          "kind" => "IXP",
          "label" => "Demo IX",
          "port_speed_mbps" => 100_000
        },
        %{"id" => "bad-kind", "kind" => "UnknownType"}
      ],
      "edges" => [
        %{
          "src_id" => "transit:192.0.2.1",
          "dst_id" => "asn:64513",
          "kind" => "border_handoff",
          "border_asn" => 64_513,
          "as_boundary_confidence" => 0.92,
          "port_speed_mbps" => 10_000,
          "avg_rtt_us" => 10_000,
          "loss_pct" => 0.0
        },
        %{
          "src_id" => "transit:192.0.2.1",
          "dst_id" => "asn:64513",
          "kind" => "border_handoff",
          "port_speed_mbps" => 100_000,
          "avg_rtt_us" => 20_000,
          "loss_pct" => 1.0
        },
        %{
          "src_id" => "sr:gw-01",
          "dst_id" => "asn:64513",
          "kind" => "egresses_to",
          "port_speed_mbps" => 25_000
        },
        %{
          "src_id" => "transit:192.0.2.1",
          "dst_id" => "198.51.100.1",
          "kind" => "traceroute_hop",
          "round_id" => "round-raw-1"
        }
      ]
    }

    assert {:ok, normalized} = ExternalProjection.normalize_snapshot(payload)
    assert length(normalized.nodes) == 3

    transit = Enum.find(normalized.nodes, &(&1.id == "transit:192.0.2.1"))
    assert transit.kind == "TransitRouter"
    assert transit.label == "border-iad-01"
    assert transit.asn == 64_512
    assert transit.expires_at == "2026-11-25T00:10:00Z"

    ixp = Enum.find(normalized.nodes, &(&1.id == "ixp:501"))
    assert ixp.port_speed_mbps == 100_000

    assert length(normalized.edges) == 2
    border = Enum.find(normalized.edges, &(&1.kind == "border_handoff"))
    assert border.avg_rtt_us == 15_000
    assert border.loss_pct == 0.5
    assert border.border_asn == 64_513
    assert border.port_speed_mbps == 100_000

    egress = Enum.find(normalized.edges, &(&1.kind == "egresses_to"))
    assert egress.port_speed_mbps == 25_000
  end

  test "rejects raw per-round hop payloads including probes-only and round_id with nodes" do
    raw_round = %{
      "schema_version" => 1,
      "generated_at" => "2026-11-25T00:00:00Z",
      "round_id" => "r-123",
      "path_hops" => [%{"hop_ttl" => 1, "ip" => "192.0.2.1"}]
    }

    assert {:ignore, :raw_per_round_hops} = ExternalProjection.normalize_snapshot(raw_round)

    probes_only = %{
      "schema_version" => 1,
      "generated_at" => "2026-11-25T00:00:00Z",
      "probes" => [%{"seq" => 1, "ip" => "192.0.2.1"}]
    }

    assert {:ignore, :raw_per_round_hops} = ExternalProjection.normalize_snapshot(probes_only)

    round_with_nodes = %{
      "schema_version" => 1,
      "generated_at" => "2026-11-25T00:00:00Z",
      "round_id" => "r-456",
      "nodes" => [%{"id" => "asn:64512", "kind" => "ASN", "asn" => 64_512}]
    }

    assert {:ignore, :raw_per_round_hops} =
             ExternalProjection.normalize_snapshot(round_with_nodes)
  end

  test "prune_timestamp returns current timestamp while stale_cutoff shifts by ttl" do
    now = ~U[2026-11-25 00:16:00Z]
    assert ExternalProjection.prune_timestamp(now) == "2026-11-25T00:16:00Z"
    assert ExternalProjection.stale_cutoff(now, 900) == "2026-11-25T00:01:00Z"
  end

  test "normalizes outage and BGP status events" do
    assert {:ok, outage_patch} =
             ExternalProjection.normalize_status_event("serviceradar.horizon.outages.region", %{
               "target_id" => "saas:api.example",
               "belief_state" => "confirmed_outage",
               "timestamp" => "2026-11-25T01:00:00Z"
             })

    assert outage_patch.entity_id == "saas:api.example"
    assert outage_patch.outage_state == "confirmed_outage"

    assert {:ok, bgp_patch} =
             ExternalProjection.normalize_status_event("serviceradar.horizon.bgp.rtbh", %{
               "covering_prefix" => "198.51.100.0/24",
               "rpki_status" => "invalid",
               "event_type" => "rtbh_blackhole",
               "timestamp" => "2026-11-25T01:00:00Z"
             })

    assert bgp_patch.entity_id == "198.51.100.0/24"
    assert bgp_patch.kind == "Prefix"
    assert bgp_patch.rpki_state == "invalid"
    assert bgp_patch.rtbh_active == true
  end

  test "HorizonTopology processor is fail-open on malformed payloads and retries transient errors" do
    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.topology.snapshot",
               "{not-json"
             )

    snapshot_json =
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900,
        "nodes" => [%{"id" => "asn:64512", "kind" => "ASN", "asn" => 64_512}],
        "edges" => []
      })

    now = ~U[2026-11-25 00:01:00Z]

    assert {:error, :transient} =
             HorizonTopology.process_message(
               "serviceradar.horizon.topology.snapshot",
               snapshot_json,
               now: now,
               projection_narrowing_enabled?: false,
               upsert_external_topology: fn _snap, _opts -> {:error, :transient} end
             )

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.topology.snapshot",
               snapshot_json,
               now: now,
               final_delivery?: true,
               projection_narrowing_enabled?: false,
               upsert_external_topology: fn _snap, _opts -> {:error, :transient} end
             )
  end

  test "leases every snapshot entity from generated_at, not from an older last_seen" do
    payload = %{
      "schema_version" => 1,
      "generated_at" => "2026-11-25T01:00:00Z",
      "ttl_secs" => 900,
      "nodes" => [
        %{"id" => "asn:64502", "kind" => "ASN", "last_seen" => "2026-11-25T00:00:00Z"}
      ],
      "edges" => [
        %{
          "src_id" => "asn:64502",
          "dst_id" => "asn:64503",
          "kind" => "as_rel_peer",
          "last_seen" => "2026-11-25T00:00:00Z"
        }
      ]
    }

    assert {:ok, %{nodes: [node], edges: [edge]}} =
             ExternalProjection.normalize_snapshot(payload)

    assert node.last_seen == "2026-11-25T00:00:00Z"
    assert node.expires_at == "2026-11-25T01:15:00Z"
    assert edge.last_seen == "2026-11-25T00:00:00Z"
    assert edge.expires_at == "2026-11-25T01:15:00Z"
  end

  test "keeps the latest observation and lease when a node id repeats, in either order" do
    later = %{"id" => "asn:64504", "kind" => "ASN", "last_seen" => "2026-11-25T00:10:00Z"}
    earlier = %{"id" => "asn:64504", "kind" => "ASN", "last_seen" => "2026-11-25T00:00:00Z"}

    for nodes <- [[later, earlier], [earlier, later]] do
      payload = %{
        "schema_version" => 1,
        "generated_at" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900,
        "nodes" => nodes,
        "edges" => []
      }

      assert {:ok, %{nodes: [node]}} = ExternalProjection.normalize_snapshot(payload)
      assert node.last_seen == "2026-11-25T00:10:00Z"
      assert node.expires_at == "2026-11-25T00:25:00Z"
    end
  end

  test "HorizonTopology acks snapshot shards older than their TTL without calling Dgraph" do
    test_pid = self()

    upsert = fn snapshot, _opts ->
      send(test_pid, {:upsert_snapshot, snapshot.generated_at})
      {:ok, %{nodes_upserted: 0, edges_upserted: 0, edges_skipped: 0}}
    end

    shard = fn generated_at ->
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => generated_at,
        "ttl_secs" => 900,
        "nodes" => [],
        "edges" => []
      })
    end

    now = ~U[2026-11-25 00:40:00Z]

    for generated_at <- ["2026-11-25T00:24:59Z", "2026-11-25T00:30:00Z"] do
      assert :ok =
               HorizonTopology.process_message(
                 "serviceradar.horizon.topology.snapshot",
                 shard.(generated_at),
                 now: now,
                 projection_narrowing_enabled?: false,
                 upsert_external_topology: upsert
               )
    end

    assert_received {:upsert_snapshot, "2026-11-25T00:30:00Z"}
    refute_received {:upsert_snapshot, _}
  end

  test "HorizonTopology skips expired outage and BGP status updates without calling Dgraph" do
    test_pid = self()

    upsert_status = fn patch, _opts ->
      send(test_pid, {:upsert_status, patch.entity_id})
      :ok
    end

    expired_bgp =
      Jason.encode!(%{
        "covering_prefix" => "198.51.100.0/24",
        "event_type" => "rtbh_blackhole",
        "timestamp" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900
      })

    expired_outage =
      Jason.encode!(%{
        "target_id" => "asn:10242",
        "belief_state" => "confirmed_outage",
        "timestamp" => "2026-11-25T00:10:00Z",
        "ttl_secs" => 900
      })

    fresh_outage =
      Jason.encode!(%{
        "target_id" => "asn:13335",
        "belief_state" => "confirmed_outage",
        "timestamp" => "2026-11-25T00:30:00Z",
        "ttl_secs" => 900
      })

    now = ~U[2026-11-25 00:40:00Z]

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.bgp.rtbh",
               expired_bgp,
               now: now,
               projection_narrowing_enabled?: false,
               upsert_external_status: upsert_status
             )

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.outages.asn",
               expired_outage,
               now: now,
               projection_narrowing_enabled?: false,
               upsert_external_status: upsert_status
             )

    refute_received {:upsert_status, _}

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.outages.asn",
               fresh_outage,
               now: now,
               projection_narrowing_enabled?: false,
               upsert_external_status: upsert_status
             )

    assert_received {:upsert_status, "asn:13335"}
  end

  test "egress-only projection filters snapshot shards to eligible ASNs/prefixes and acks out-of-set shards with zero graph calls" do
    test_pid = self()

    egress_set = %{
      eligible_asns: MapSet.new([64_500]),
      eligible_prefixes: MapSet.new(["203.0.113.0/24"])
    }

    upsert = fn snap, _opts ->
      send(test_pid, {:upserted, snap})

      {:ok,
       %{nodes_upserted: length(snap.nodes), edges_upserted: length(snap.edges), edges_skipped: 0}}
    end

    now = ~U[2026-11-25 00:05:00Z]

    out_of_set_shard =
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900,
        "nodes" => [
          %{"id" => "asn:64599", "kind" => "ASN", "asn" => 64_599},
          %{"id" => "vantage:probe-1", "kind" => "Vantage"},
          %{"id" => "ixp:10", "kind" => "IXP"},
          %{"id" => "fac:20", "kind" => "Facility"},
          %{"id" => "transit:192.0.2.1", "kind" => "TransitRouter"},
          %{"id" => "anycast:1", "kind" => "AnycastPop"},
          %{"id" => "saas:app-1", "kind" => "SaasTarget"},
          %{"id" => "198.51.100.0/24", "kind" => "Prefix", "asn" => 64_599}
        ],
        "edges" => [
          %{"src_id" => "asn:64599", "dst_id" => "asn:64500", "kind" => "as_rel_provider"}
        ]
      })

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.topology.snapshot",
               out_of_set_shard,
               now: now,
               projection_narrowing_enabled?: true,
               egress_set: egress_set,
               upsert_external_topology: upsert,
               reconcile_egress_fun: fn -> :ok end
             )

    refute_received {:upserted, _}

    mixed_shard =
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900,
        "nodes" => [
          %{"id" => "asn:64500", "kind" => "ASN", "asn" => 64_500, "label" => "Example ISP"},
          %{
            "id" => "203.0.113.0/24",
            "kind" => "Prefix",
            "asn" => 64_500,
            "rpki_state" => "valid"
          },
          %{"id" => "asn:64599", "kind" => "ASN", "asn" => 64_599},
          %{"id" => "saas:app-1", "kind" => "SaasTarget"}
        ],
        "edges" => [
          %{"src_id" => "asn:64599", "dst_id" => "asn:64500", "kind" => "as_rel_provider"}
        ]
      })

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.topology.snapshot",
               mixed_shard,
               now: now,
               projection_narrowing_enabled?: true,
               egress_set: egress_set,
               upsert_external_topology: upsert,
               reconcile_egress_fun: fn -> :ok end
             )

    assert_received {:upserted, snap}
    assert Enum.sort(Enum.map(snap.nodes, & &1.id)) == ["203.0.113.0/24", "asn:64500"]
    assert snap.edges == []
  end

  test "both snapshot shard orders converge via Horizon egress status lookup" do
    now = ~U[2026-11-25 00:05:00Z]

    asn_shard =
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900,
        "nodes" => [
          %{"id" => "asn:64500", "kind" => "ASN", "asn" => 64_500, "label" => "Origin ISP"},
          %{"id" => "asn:64588", "kind" => "ASN", "asn" => 64_588}
        ],
        "edges" => []
      })

    prefix_shard =
      Jason.encode!(%{
        "schema_version" => 1,
        "generated_at" => "2026-11-25T00:00:00Z",
        "ttl_secs" => 900,
        "nodes" => [
          %{
            "id" => "203.0.113.0/24",
            "kind" => "Prefix",
            "asn" => 64_500,
            "rpki_state" => "valid"
          },
          %{"id" => "198.51.100.0/24", "kind" => "Prefix", "asn" => 64_588}
        ],
        "edges" => []
      })

    for {order_name, shards} <- [
          {:asn_first, [asn_shard, prefix_shard]},
          {:prefix_first, [prefix_shard, asn_shard]}
        ] do
      table = :"egress_order_cache_#{order_name}_#{System.unique_integer([:positive])}"
      written = fn -> %{} end |> Agent.start_link() |> elem(1)
      reconciles = fn -> 0 end |> Agent.start_link() |> elem(1)

      opts = [
        now: now,
        projection_narrowing_enabled?: true,
        cache_table: table,
        egress_scope: %{asns: [], prefixes: ["203.0.113.0/24"], addresses: ["203.0.113.10"]},
        upstream_resolver: fn ->
          {:ok, %{base_url: "https://horizon.example.net", api_key: "test-key"}}
        end,
        http_post: fn _url, _body, _headers, _req_opts ->
          {:ok,
           %{
             status: 200,
             body: %{
               "rpki_stale" => false,
               "asns" => [%{"asn" => 64_500, "outages" => []}],
               "prefixes" => [],
               "addresses" => [
                 %{
                   "address" => "203.0.113.10",
                   "status" => "covered",
                   "covering_prefix" => %{
                     "prefix" => "203.0.113.0/24",
                     "rtbh_active" => false,
                     "rpki" => %{
                       "status" => "evaluated",
                       "origins" => [
                         %{"origin_asn" => 64_500, "status" => "valid", "max_length" => 24}
                       ]
                     }
                   },
                   "origin_asns" => [
                     %{"asn" => 64_500, "as_name" => "Origin ISP", "country_code" => "US"}
                   ]
                 }
               ]
             }
           }}
        end,
        upsert_external_topology: fn snap, _opts ->
          Agent.update(written, fn acc ->
            Enum.reduce(snap.nodes, acc, &Map.put(&2, &1.id, &1))
          end)

          {:ok, %{nodes_upserted: length(snap.nodes), edges_upserted: 0, edges_skipped: 0}}
        end,
        reconcile_egress_fun: fn ->
          Agent.update(reconciles, &(&1 + 1))
          :ok
        end
      ]

      for shard <- shards do
        assert :ok =
                 HorizonTopology.process_message(
                   "serviceradar.horizon.topology.snapshot",
                   shard,
                   opts
                 )
      end

      stored = Agent.get(written, & &1)
      assert stored |> Map.keys() |> Enum.sort() == ["203.0.113.0/24", "asn:64500"]
      assert stored["203.0.113.0/24"].rpki_state == "valid"
      assert stored["asn:64500"].label == "Origin ISP"
      assert Agent.get(reconciles, & &1) >= 1
    end
  end

  test "address added between snapshots writes covering prefix and origin ASN without waiting for next snapshot" do
    table = :"egress_between_snapshots_#{System.unique_integer([:positive])}"
    written = fn -> %{} end |> Agent.start_link() |> elem(1)
    reconciles = fn -> 0 end |> Agent.start_link() |> elem(1)

    opts = [
      now: ~U[2026-11-25 00:10:00Z],
      cache_table: table,
      egress_scope: %{
        asns: [],
        prefixes: ["198.51.100.0/24"],
        addresses: ["198.51.100.25", "192.0.2.9"]
      },
      upstream_resolver: fn ->
        {:ok, %{base_url: "https://horizon.example.net", api_key: "test-key"}}
      end,
      http_post: fn _url, _body, _headers, _req_opts ->
        {:ok,
         %{
           status: 200,
           body: %{
             "rpki_stale" => false,
             "asns" => [],
             "prefixes" => [],
             "addresses" => [
               %{
                 "address" => "198.51.100.25",
                 "status" => "covered",
                 "covering_prefix" => %{
                   "prefix" => "198.51.100.0/24",
                   "rtbh_active" => true,
                   "rpki" => %{
                     "status" => "evaluated",
                     "origins" => [
                       %{"origin_asn" => 64_510, "status" => "invalid", "max_length" => 24}
                     ]
                   }
                 },
                 "origin_asns" => [
                   %{"asn" => 64_510, "as_name" => "New Upstream", "country_code" => "US"}
                 ]
               },
               %{
                 "address" => "192.0.2.9",
                 "status" => "not_covered"
               }
             ]
           }
         }}
      end,
      upsert_external_topology: fn snap, _opts ->
        Agent.update(written, fn acc -> Enum.reduce(snap.nodes, acc, &Map.put(&2, &1.id, &1)) end)
        {:ok, %{nodes_upserted: length(snap.nodes), edges_upserted: 0, edges_skipped: 0}}
      end,
      reconcile_egress_fun: fn ->
        Agent.update(reconciles, &(&1 + 1))
        :ok
      end
    ]

    assert {:ok, egress_set, meta} = HorizonEgressLookup.sync_egress_entities(opts)
    assert meta.lookup_succeeded?
    assert meta.covering_changed?
    assert MapSet.member?(egress_set.eligible_prefixes, "198.51.100.0/24")
    refute MapSet.member?(egress_set.eligible_prefixes, "192.0.2.0/24")
    assert MapSet.member?(egress_set.eligible_asns, 64_510)

    stored = Agent.get(written, & &1)
    assert stored |> Map.keys() |> Enum.sort() == ["198.51.100.0/24", "asn:64510"]
    assert stored["198.51.100.0/24"].rtbh_active == true
    assert stored["198.51.100.0/24"].rpki_state == "invalid"
    assert stored["asn:64510"].label == "New Upstream"
    assert Agent.get(reconciles, & &1) == 1
  end

  test "egress-only status patches apply to projected upstream ASNs and egress prefixes and skip out-of-set entities" do
    test_pid = self()

    egress_set = %{
      eligible_asns: MapSet.new([64_500]),
      eligible_prefixes: MapSet.new(["203.0.113.0/24"])
    }

    upsert_status = fn patch, _opts ->
      send(test_pid, {:status_patch, patch.entity_id})
      :ok
    end

    now = ~U[2026-11-25 00:05:00Z]

    common_opts = [
      now: now,
      projection_narrowing_enabled?: true,
      egress_set: egress_set,
      upsert_external_status: upsert_status
    ]

    in_set_asn =
      Jason.encode!(%{
        "target_id" => "asn:64500",
        "belief_state" => "confirmed_outage",
        "timestamp" => "2026-11-25T00:04:00Z"
      })

    in_set_prefix =
      Jason.encode!(%{
        "covering_prefix" => "203.0.113.0/24",
        "rpki_status" => "invalid",
        "event_type" => "rtbh_blackhole",
        "timestamp" => "2026-11-25T00:04:00Z"
      })

    out_of_set_asn =
      Jason.encode!(%{
        "target_id" => "asn:64599",
        "belief_state" => "confirmed_outage",
        "timestamp" => "2026-11-25T00:04:00Z"
      })

    out_of_set_saas =
      Jason.encode!(%{
        "target_id" => "saas:api.example",
        "belief_state" => "confirmed_outage",
        "timestamp" => "2026-11-25T00:04:00Z"
      })

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.outages.asn",
               in_set_asn,
               common_opts
             )

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.bgp.rtbh",
               in_set_prefix,
               common_opts
             )

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.outages.asn",
               out_of_set_asn,
               common_opts
             )

    assert :ok =
             HorizonTopology.process_message(
               "serviceradar.horizon.outages.saas",
               out_of_set_saas,
               common_opts
             )

    assert_received {:status_patch, "asn:64500"}
    assert_received {:status_patch, "203.0.113.0/24"}
    refute_received {:status_patch, _}
  end

  test "status patches serve from cached egress set without reloading scope or calling Horizon after cold start" do
    table = :"status_patch_cached_#{System.unique_integer([:positive])}"
    scope_calls = fn -> 0 end |> Agent.start_link() |> elem(1)
    http_calls = fn -> 0 end |> Agent.start_link() |> elem(1)
    test_pid = self()

    opts = [
      now: ~U[2026-11-25 00:05:00Z],
      projection_narrowing_enabled?: true,
      cache_table: table,
      scope_loader: fn ->
        Agent.update(scope_calls, &(&1 + 1))
        {:ok, %{asns: [64_500], prefixes: [], addresses: ["203.0.113.10"]}}
      end,
      upstream_resolver: fn ->
        {:ok, %{base_url: "https://horizon.example.net", api_key: "test-key"}}
      end,
      http_post: fn _url, _body, _headers, _req_opts ->
        Agent.update(http_calls, &(&1 + 1))

        {:ok,
         %{
           status: 200,
           body: %{
             "asns" => [%{"asn" => 64_500, "outages" => []}],
             "prefixes" => [],
             "addresses" => [
               %{
                 "address" => "203.0.113.10",
                 "status" => "covered",
                 "covering_prefix" => %{"prefix" => "203.0.113.0/24"},
                 "origin_asns" => [%{"asn" => 64_500}]
               }
             ]
           }
         }}
      end,
      upsert_external_status: fn patch, _opts ->
        send(test_pid, {:cached_status_patch, patch.entity_id})
        :ok
      end
    ]

    patch_asn =
      Jason.encode!(%{
        "target_id" => "asn:64500",
        "belief_state" => "confirmed_outage",
        "timestamp" => "2026-11-25T00:04:00Z"
      })

    patch_prefix =
      Jason.encode!(%{
        "covering_prefix" => "203.0.113.0/24",
        "rpki_status" => "invalid",
        "timestamp" => "2026-11-25T00:04:00Z"
      })

    # Cold start loads scope + calls Horizon once.
    assert :ok =
             HorizonTopology.process_message("serviceradar.horizon.outages.asn", patch_asn, opts)

    assert_received {:cached_status_patch, "asn:64500"}
    assert Agent.get(scope_calls, & &1) == 1
    assert Agent.get(http_calls, & &1) == 1

    # Subsequent status patches serve from the cached egress set with zero scope/HTTP calls.
    assert :ok =
             HorizonTopology.process_message("serviceradar.horizon.bgp.rpki", patch_prefix, opts)

    assert_received {:cached_status_patch, "203.0.113.0/24"}
    assert Agent.get(scope_calls, & &1) == 1
    assert Agent.get(http_calls, & &1) == 1
  end
end
