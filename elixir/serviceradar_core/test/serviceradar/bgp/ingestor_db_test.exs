defmodule ServiceRadar.BGP.IngestorDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.BGP.Ingestor
  alias ServiceRadar.Repo

  @moduletag :integration

  test "upserts duplicate BGP observations into a single aggregated row" do
    observation = %{
      timestamp: ~U[2026-02-15 12:34:25Z],
      source_protocol: "netflow",
      as_path: [64_512, 64_513, 64_514],
      bgp_communities: [6_553_800, 6_553_801],
      src_ip: "192.0.2.10",
      dst_ip: "198.51.100.20",
      bytes: 1_500,
      packets: 10,
      metadata: %{"sampler_address" => "192.0.2.1"}
    }

    assert {:ok, first_id} = Ingestor.upsert_observation(observation)

    assert {:ok, second_id} =
             Ingestor.upsert_observation(%{
               observation
               | timestamp: ~U[2026-02-15 12:34:55Z],
                 bytes: 500,
                 packets: 5
             })

    assert second_id == first_id

    assert {:ok, %{rows: [[count, total_bytes, total_packets, flow_count]]}} =
             Repo.query(
               """
               SELECT COUNT(*), SUM(total_bytes), SUM(total_packets), SUM(flow_count)
               FROM platform.bgp_routing_info
               WHERE timestamp = $1
                 AND source_protocol = 'netflow'
                 AND as_path = $2
               """,
               [~U[2026-02-15 12:34:00Z], [64_512, 64_513, 64_514]]
             )

    assert count == 1
    assert total_bytes == Decimal.new(2_000)
    assert total_packets == Decimal.new(15)
    assert flow_count == 2
  end

  test "deduplicates redelivered observations with the same idempotency_key" do
    base = %{
      timestamp: ~U[2026-02-15 12:35:10Z],
      source_protocol: "netflow",
      as_path: [64_512, 64_520],
      bgp_communities: [6_553_900],
      src_ip: "192.0.2.30",
      dst_ip: "198.51.100.40",
      bytes: 1_200,
      packets: 8,
      idempotency_key: "bgp:seq:FLOWS:1001",
      metadata: %{"sampler_address" => "192.0.2.1"}
    }

    assert {:ok, first_id} = Ingestor.upsert_observation(base)
    assert {:ok, redelivered_id} = Ingestor.upsert_observation(base)
    assert redelivered_id == first_id

    # A distinct message in the same 1-minute bucket must still aggregate.
    assert {:ok, second_id} =
             Ingestor.upsert_observation(%{
               base
               | timestamp: ~U[2026-02-15 12:35:45Z],
                 bytes: 300,
                 packets: 2,
                 idempotency_key: "bgp:seq:FLOWS:1002"
             })

    assert second_id == first_id

    assert {:ok, %{rows: [[count, total_bytes, total_packets, flow_count]]}} =
             Repo.query(
               """
               SELECT COUNT(*), SUM(total_bytes), SUM(total_packets), SUM(flow_count)
               FROM platform.bgp_routing_info
               WHERE timestamp = $1
                 AND source_protocol = 'netflow'
                 AND as_path = $2
               """,
               [~U[2026-02-15 12:35:00Z], [64_512, 64_520]]
             )

    assert count == 1
    assert total_bytes == Decimal.new(1_500)
    assert total_packets == Decimal.new(10)
    assert flow_count == 2
  end

  test "prepare_batch/1 deduplicates by idempotency_key and sorts deterministically" do
    obs_a = %{
      timestamp: ~U[2026-02-15 12:36:12Z],
      source_protocol: "netflow",
      as_path: [64_512, 64_513],
      src_ip: "192.0.2.10",
      dst_ip: "203.0.113.10",
      bytes: 100,
      packets: 1,
      idempotency_key: "bgp:seq:FLOWS:2001"
    }

    obs_b = %{
      timestamp: ~U[2026-02-15 12:36:35Z],
      source_protocol: "netflow",
      as_path: [64_512, 64_514],
      src_ip: "192.0.2.11",
      dst_ip: "203.0.113.11",
      bytes: 200,
      packets: 2,
      idempotency_key: "bgp:seq:FLOWS:2002"
    }

    assert {:ok, prepared_ab} = Ingestor.prepare_batch([obs_a, obs_b, obs_a])
    assert {:ok, prepared_ba} = Ingestor.prepare_batch([obs_b, obs_a])

    assert Enum.map(prepared_ab, &Ingestor.conflict_key/1) ==
             Enum.map(prepared_ba, &Ingestor.conflict_key/1)

    assert Enum.map(prepared_ab, & &1.idempotency_key) == [
             "bgp:seq:FLOWS:2001",
             "bgp:seq:FLOWS:2002"
           ]
  end

  test "batch_upsert_observations/1 is idempotent across redelivered reordered batches" do
    obs_a = %{
      timestamp: ~U[2026-02-15 12:37:05Z],
      source_protocol: "netflow",
      as_path: [64_512, 64_530],
      src_ip: "192.0.2.50",
      dst_ip: "203.0.113.50",
      bytes: 400,
      packets: 4,
      idempotency_key: "bgp:seq:FLOWS:3001"
    }

    obs_b = %{
      timestamp: ~U[2026-02-15 12:37:20Z],
      source_protocol: "netflow",
      as_path: [64_512, 64_531],
      src_ip: "192.0.2.51",
      dst_ip: "203.0.113.51",
      bytes: 600,
      packets: 6,
      idempotency_key: "bgp:seq:FLOWS:3002"
    }

    assert {:ok, first_ids} = Ingestor.batch_upsert_observations([obs_b, obs_a])
    assert {:ok, second_ids} = Ingestor.batch_upsert_observations([obs_a, obs_b])
    assert second_ids == first_ids

    assert {:ok, %{rows: [[count, total_bytes, total_packets, flow_count]]}} =
             Repo.query(
               """
               SELECT COUNT(*), SUM(total_bytes), SUM(total_packets), SUM(flow_count)
               FROM platform.bgp_routing_info
               WHERE timestamp = $1
                 AND source_protocol = 'netflow'
                 AND as_path IN ($2::bigint[], $3::bigint[])
               """,
               [~U[2026-02-15 12:37:00Z], [64_512, 64_530], [64_512, 64_531]]
             )

    assert count == 2
    assert total_bytes == Decimal.new(1_000)
    assert total_packets == Decimal.new(10)
    assert flow_count == 2
  end

  test "stores, aggregates, and deduplicates 4-byte ASNs and unsigned 32-bit communities" do
    as_path = [64_512, 4_200_000_001]
    communities = [4_227_072_001]

    observation = %{
      timestamp: ~U[2026-02-15 12:38:10Z],
      source_protocol: "netflow",
      as_path: as_path,
      bgp_communities: communities,
      src_ip: "192.0.2.60",
      dst_ip: "198.51.100.60",
      bytes: 900,
      packets: 9,
      metadata: %{"sampler_address" => "192.0.2.1"}
    }

    assert {:ok, first_id} = Ingestor.upsert_observation(observation)

    assert {:ok, conflict_id} =
             Ingestor.upsert_observation(%{
               observation
               | timestamp: ~U[2026-02-15 12:38:40Z],
                 bytes: 300,
                 packets: 3
             })

    assert conflict_id == first_id

    idempotent =
      Map.merge(observation, %{
        timestamp: ~U[2026-02-15 12:39:15Z],
        src_ip: "192.0.2.61",
        dst_ip: "203.0.113.61",
        bytes: 400,
        packets: 4,
        idempotency_key: "bgp:seq:FLOWS:4001"
      })

    assert {:ok, idempotent_id} = Ingestor.upsert_observation(idempotent)
    assert {:ok, redelivered_id} = Ingestor.upsert_observation(idempotent)
    assert redelivered_id == idempotent_id

    assert {:ok,
            %{
              rows: [
                [stored_as_path, stored_communities, total_bytes, total_packets, flow_count]
              ]
            }} =
             Repo.query(
               """
               SELECT as_path, bgp_communities, total_bytes, total_packets, flow_count
               FROM platform.bgp_routing_info
               WHERE timestamp = $1
                 AND source_protocol = 'netflow'
                 AND as_path = $2
                 AND COALESCE(bgp_communities, ARRAY[]::bigint[]) = $3::bigint[]
               """,
               [~U[2026-02-15 12:38:00Z], as_path, communities]
             )

    assert stored_as_path == as_path
    assert stored_communities == communities
    assert total_bytes == 1_200
    assert total_packets == 12
    assert flow_count == 2

    assert {:ok, %{rows: [[idempotent_flow_count, idempotent_as_path, idempotent_communities]]}} =
             Repo.query(
               """
               SELECT flow_count, as_path, bgp_communities
               FROM platform.bgp_routing_info
               WHERE timestamp = $1
                 AND source_protocol = 'netflow'
                 AND as_path = $2
               """,
               [~U[2026-02-15 12:39:00Z], as_path]
             )

    assert idempotent_flow_count == 1
    assert idempotent_as_path == as_path
    assert idempotent_communities == communities
  end
end
