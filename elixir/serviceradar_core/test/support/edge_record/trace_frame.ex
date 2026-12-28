defmodule ServiceRadar.TestSupport.EdgeRecord.TraceFrame do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.AgentScheduledMtrTraceBatchV1
  alias Serviceradar.Edge.V1.AgentScheduledMtrTraceV1
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.MtrHopReplyDiagnosticsV1
  alias Serviceradar.Edge.V1.MtrMplsLabelV1
  alias Serviceradar.Edge.V1.MtrTcpHandshakeDiagnosticsV1
  alias Serviceradar.Edge.V1.MtrTraceEventV1
  alias Serviceradar.Edge.V1.MtrTraceHopV1
  alias ServiceRadar.SweepJobs.ExecutionSlots
  alias ServiceRadar.TestSupport.EdgeRecord.Common

  @scheduled_mtr_contract "serviceradar.mtr.scheduled_trace"

  def build_scheduled_mtr_frame(opts \\ []) do
    {gateway?, opts} = Keyword.pop(opts, :gateway?, false)
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor)
    gateway_id = if gateway?, do: Common.attach_gateway!(agent_id, actor)

    {:ok, grant} =
      OutputGrants.reconcile(agent_id, @scheduled_mtr_contract, partition.id)

    key = IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
    now = DateTime.utc_now()

    contract = %{
      contract_id: @scheduled_mtr_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "scheduled-mtr-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 1_000,
      max_projected_write_bytes: 2_048_000
    }

    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims

    trace_id_bytes = Ecto.UUID.dump!(ExecutionSlots.mint_id(now))
    trace_uuid = Ecto.UUID.load!(trace_id_bytes)
    trace_event_id = Ecto.UUID.dump!(ExecutionSlots.mint_id(now))
    observed_nano = 1_780_000_000_000_000_000

    batch = %AgentScheduledMtrTraceBatchV1{
      traces: [
        %AgentScheduledMtrTraceV1{
          check_id: "mtr-check-01",
          check_name: "Synthetic Edge Core Link",
          device_id: "sr:0197f8a0-0000-7000-8000-000000000001",
          execution_source: :SWEEP_EXECUTION_SOURCE_SCHEDULED_CHECK,
          probed_hops: 4,
          last_responding_hop: 2,
          tcp_port: 443,
          tcp_probe_mode: :MTR_TCP_PROBE_MODE_V1_SYN,
          trace: %MtrTraceEventV1{
            trace_id: trace_id_bytes,
            event_id: trace_event_id,
            sweep_host_address: <<192, 0, 2, 10>>,
            device_hint: "sr:0197f8a0-0000-7000-8000-000000000001",
            observed_at_unix_nano: observed_nano,
            attempted: true,
            outcome: :MTR_OUTCOME_REACHED,
            target: "target.example.com",
            resolved_address: <<192, 0, 2, 10>>,
            protocol: :TRANSPORT_PROTOCOL_TCP,
            ip_version: 4,
            packet_size: 64,
            target_reached: true,
            total_hops: 2,
            hops: [
              %MtrTraceHopV1{
                hop_number: 1,
                address: <<198, 51, 100, 1>>,
                hostname: "hop1.example.com",
                ecmp_addresses: [<<198, 51, 100, 2>>],
                mpls_labels: [
                  %MtrMplsLabelV1{
                    label: 24_001,
                    experimental: 0,
                    bottom_of_stack: true,
                    ttl: 63
                  }
                ],
                asn: 64_512,
                asn_org: "Example Transit AS64512",
                sent: 10,
                received: 10,
                loss_pct: 0.0,
                last_micro: 1_200,
                avg_micro: 1_150,
                min_micro: 1_000,
                max_micro: 1_400,
                stddev_micro: 120,
                jitter_micro: 80,
                jitter_worst_micro: 200,
                jitter_interarrival_micro: 95
              },
              %MtrTraceHopV1{
                hop_number: 2,
                address: <<192, 0, 2, 10>>,
                hostname: "target.example.com",
                asn: 64_513,
                asn_org: "Example Edge AS64513",
                sent: 10,
                received: 9,
                loss_pct: 10.0,
                last_micro: 3_400,
                avg_micro: 3_200,
                min_micro: 2_900,
                max_micro: 3_800,
                stddev_micro: 250,
                jitter_micro: 140,
                jitter_worst_micro: 400,
                jitter_interarrival_micro: 160
              }
            ]
          },
          tcp_handshake: %MtrTcpHandshakeDiagnosticsV1{
            ttl: 64,
            attempts: 3,
            syn_sent: 4,
            synack_received: 3,
            rst_received: 0,
            unanswered: 1,
            syn_drop_pct: 25.0,
            syn_retransmits: 1,
            answered_after_retx: 1,
            ack_mismatch: 0,
            synack_duplicates: 0,
            rtt_min_us: 2_900,
            rtt_avg_us: 3_200,
            rtt_max_us: 3_800,
            server_response_us: 3_100,
            has_server_response_us: true
          },
          hop_diagnostics: [
            %MtrHopReplyDiagnosticsV1{
              hop_number: 1,
              reply_time_exceeded: 10
            },
            %MtrHopReplyDiagnosticsV1{
              hop_number: 2,
              has_unreachable_code: true,
              unreachable_code: 3,
              reply_unreachable: 1,
              reply_synack: 8
            }
          ]
        }
      ]
    }

    legacy_payload = %{
      "results" => [
        %{
          "trace_uuid" => trace_uuid,
          "check_id" => "mtr-check-01",
          "check_name" => "Synthetic Edge Core Link",
          "target" => "target.example.com",
          "device_id" => "sr:0197f8a0-0000-7000-8000-000000000001",
          "available" => true,
          "timestamp" => observed_nano,
          "error" => nil,
          "trace" => %{
            "target" => "target.example.com",
            "target_ip" => "192.0.2.10",
            "target_reached" => true,
            "total_hops" => 2,
            "probed_hops" => 4,
            "last_responding_hop" => 2,
            "protocol" => "tcp",
            "tcp_port" => 443,
            "tcp_probe_mode" => "syn",
            "ip_version" => 4,
            "packet_size" => 64,
            "timestamp" => observed_nano,
            "tcp_handshake" => %{
              "ttl" => 64,
              "attempts" => 3,
              "syn_sent" => 4,
              "synack_received" => 3,
              "rst_received" => 0,
              "unanswered" => 1,
              "syn_drop_pct" => 25.0,
              "syn_retransmits" => 1,
              "answered_after_retx" => 1,
              "ack_mismatch" => 0,
              "synack_duplicates" => 0,
              "rtt_min_us" => 2_900,
              "rtt_avg_us" => 3_200,
              "rtt_max_us" => 3_800,
              "server_response_us" => 3_100
            },
            "hops" => [
              %{
                "hop_number" => 1,
                "addr" => "198.51.100.1",
                "hostname" => "hop1.example.com",
                "ecmp_addrs" => ["198.51.100.2"],
                "asn" => %{"asn" => 64_512, "org" => "Example Transit AS64512"},
                "mpls_labels" => [%{"label" => 24_001, "exp" => 0, "s" => true, "ttl" => 63}],
                "sent" => 10,
                "received" => 10,
                "loss_pct" => 0.0,
                "last_us" => 1_200,
                "avg_us" => 1_150,
                "min_us" => 1_000,
                "max_us" => 1_400,
                "stddev_us" => 120,
                "jitter_us" => 80,
                "jitter_worst_us" => 200,
                "jitter_interarrival_us" => 95,
                "reply_time_exceeded" => 10
              },
              %{
                "hop_number" => 2,
                "addr" => "192.0.2.10",
                "hostname" => "target.example.com",
                "ecmp_addrs" => [],
                "asn" => %{"asn" => 64_513, "org" => "Example Edge AS64513"},
                "mpls_labels" => nil,
                "sent" => 10,
                "received" => 9,
                "loss_pct" => 10.0,
                "last_us" => 3_400,
                "avg_us" => 3_200,
                "min_us" => 2_900,
                "max_us" => 3_800,
                "stddev_us" => 250,
                "jitter_us" => 140,
                "jitter_worst_us" => 400,
                "jitter_interarrival_us" => 160,
                "unreachable_code" => 3,
                "reply_unreachable" => 1,
                "reply_synack" => 8
              }
            ]
          }
        }
      ]
    }

    payload = AgentScheduledMtrTraceBatchV1.encode(batch)

    record = %EdgeRecordV1{
      event_id: Ecto.UUID.dump!(ExecutionSlots.mint_id(now)),
      output_contract:
        struct(
          EdgeOutputContractRef,
          Map.take(claims, [
            :contract_id,
            :contract_version,
            :contract_bundle_sha256,
            :registry_epoch,
            :registry_snapshot_sha256,
            :effective_grant_sha256
          ])
        ),
      production_capability: production,
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      encoded_size: byte_size(payload),
      uncompressed_size: byte_size(payload),
      payload_sha256: :crypto.hash(:sha256, payload),
      producer_context: %EdgeProducerContext{
        origin_kind: :EDGE_ORIGIN_KIND_AGENT,
        origin_principal_id: agent_id,
        producer_instance_id: agent_id,
        producer_assignment_id: claims.producer_assignment_id,
        authority_epoch: claims.authority_epoch,
        run_id: claims.run_id,
        run_shard: 0,
        scope_id: claims.scope_id,
        scope_sha256: claims.scope_sha256,
        package_id: claims.package_id,
        package_sha256: claims.package_sha256
      },
      route_profile: :EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
      traffic_class: :EDGE_RECORD_TRAFFIC_CLASS_BULK,
      network_scope_id: Ecto.UUID.dump!(partition.id),
      projected_row_count: length(batch.traces),
      projected_write_bytes: 0,
      cost_model_version: 1,
      payload: payload
    }

    slot = %{
      network_scope_id: record.network_scope_id,
      authenticated_agent_id: agent_id,
      spool_id: Common.random_uuid(7),
      sequence: 1
    }

    record
    |> Common.encode_frame(batch, slot, opts)
    |> Map.merge(%{
      agent_id: agent_id,
      partition_id: partition.id,
      partition_slug: partition.slug,
      gateway_id: gateway_id,
      trace_uuid: trace_uuid,
      legacy_payload: legacy_payload
    })
  end
end
