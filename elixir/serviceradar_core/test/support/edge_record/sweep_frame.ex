defmodule ServiceRadar.TestSupport.EdgeRecord.SweepFrame do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.SweepHostObservationV1
  alias Serviceradar.Edge.V1.SweepIcmpSummaryV1
  alias Serviceradar.Edge.V1.SweepOpenPortV1
  alias Serviceradar.Edge.V1.SweepPortErrorV1
  alias Serviceradar.Edge.V1.SweepTestV1
  alias Serviceradar.Edge.V1.UnleasedSweepHostResultV1
  alias Serviceradar.Edge.V1.UnleasedSweepPortCountV1
  alias Serviceradar.Edge.V1.UnleasedSweepPortResultV1
  alias Serviceradar.Edge.V1.UnleasedSweepResultsBatchV1
  alias ServiceRadar.SweepJobs.ExecutionSlots
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.TestSupport.EdgeRecord.Common

  @unleased_sweep_contract "serviceradar.sweep.unleased_results"

  # An unleased group's results: one host reached by ICMP with SSH open and HTTPS closed, and one
  # host ICMP did not reach, both tested on the same two ports.
  def build_unleased_sweep_frame(opts \\ []) do
    {batch_override, opts} = Keyword.pop(opts, :batch)
    {gateway?, opts} = Keyword.pop(opts, :gateway?, false)
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor)

    gateway_id = if gateway?, do: Common.attach_gateway!(agent_id, actor)

    group =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "unleased-#{System.unique_integer([:positive])}",
          partition: partition.slug,
          enabled: false,
          interval: "15m",
          agent_ids: [agent_id],
          static_targets: Common.fixture_targets(batch_override),
          sweep_modes: ["icmp", "tcp_connect"],
          ports: [22, 443]
        },
        actor: actor
      )
      |> Common.fixture_group_id(batch_override)
      |> Ash.create!()

    {:ok, grant} =
      OutputGrants.reconcile(agent_id, @unleased_sweep_contract, partition.id)

    key = IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
    now = DateTime.utc_now()

    contract = %{
      contract_id: @unleased_sweep_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "unleased-sweep-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 10_000,
      max_projected_write_bytes: 20_480_000
    }

    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims
    execution_id = Ecto.UUID.generate()

    batch = %UnleasedSweepResultsBatchV1{
      execution_id: Ecto.UUID.dump!(execution_id),
      sweep_group_id: Ecto.UUID.dump!(group.id),
      network_cidr: "192.0.2.10/31",
      last_sweep_unix_nano: DateTime.to_unix(now, :nanosecond),
      chunk_index: 0,
      total_chunks: 1,
      is_final: true,
      expected_total_hosts: 2,
      available_hosts: 1,
      tested_checks: [
        %SweepTestV1{mode: :SWEEP_MODE_ICMP, protocol: :TRANSPORT_PROTOCOL_ICMP},
        %SweepTestV1{mode: :SWEEP_MODE_TCP_CONNECT, protocol: :TRANSPORT_PROTOCOL_TCP, port: 22},
        %SweepTestV1{mode: :SWEEP_MODE_TCP_CONNECT, protocol: :TRANSPORT_PROTOCOL_TCP, port: 443}
      ],
      port_counts: [
        %UnleasedSweepPortCountV1{port: 22, available: 1},
        %UnleasedSweepPortCountV1{port: 443, available: 0}
      ],
      hosts: [
        %SweepHostObservationV1{
          address: <<192, 0, 2, 10>>,
          icmp: %SweepIcmpSummaryV1{
            target_reached: true,
            round_trip_micro: 1_500,
            packet_loss_pct: 0.0
          },
          open_ports: [
            %SweepOpenPortV1{tested_check_index: 1, response_time_nano: 2_000_000, service: "ssh"}
          ],
          port_errors: [%SweepPortErrorV1{tested_check_index: 2, error_code: "closed"}]
        },
        %SweepHostObservationV1{
          address: <<192, 0, 2, 11>>,
          icmp: %SweepIcmpSummaryV1{target_reached: false, packet_loss_pct: 100.0},
          port_errors: [
            %SweepPortErrorV1{tested_check_index: 1, error_code: "closed"},
            %SweepPortErrorV1{tested_check_index: 2, error_code: "closed"}
          ]
        }
      ],
      host_results: [
        %UnleasedSweepHostResultV1{
          available: true,
          response_time_nano: 1_500_000,
          icmp_round_trip_nano: 1_500_000,
          first_seen: "2026-06-01T11:00:00Z",
          last_seen: "2026-06-01T12:00:00Z",
          port_results: [
            %UnleasedSweepPortResultV1{
              port: 22,
              available: true,
              response_time_nano: 2_000_000,
              service: "ssh"
            },
            %UnleasedSweepPortResultV1{port: 443, response_time_nano: 900_000}
          ]
        },
        %UnleasedSweepHostResultV1{
          first_seen: "2026-06-01T11:00:00Z",
          last_seen: "2026-06-01T12:00:00Z",
          port_results: [
            %UnleasedSweepPortResultV1{port: 22},
            %UnleasedSweepPortResultV1{port: 443}
          ]
        }
      ]
    }

    batch = batch_override || batch
    execution_id = Ecto.UUID.load!(batch.execution_id)
    payload = UnleasedSweepResultsBatchV1.encode(batch)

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
      projected_row_count: length(batch.hosts),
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
      group_id: group.id,
      execution_id: execution_id
    })
  end
end
