defmodule ServiceRadar.TestSupport.EdgeRecord.Lease do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.HashGrammar
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.ProjectionRows
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.SweepHostObservationV1
  alias Serviceradar.Edge.V1.SweepIcmpSummaryV1
  alias Serviceradar.Edge.V1.SweepObservationBatchV1
  alias Serviceradar.Edge.V1.SweepOpenPortV1
  alias Serviceradar.Edge.V1.SweepTcpSummaryV1
  alias Serviceradar.Edge.V1.SweepTestV1
  alias ServiceRadar.SweepJobs.ExecutionSlots
  alias ServiceRadar.SweepJobs.LeaseCapabilities
  alias ServiceRadar.SweepJobs.ProducerAssignments
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.TestSupport.EdgeRecord.Common

  def build_frame(opts \\ []) do
    slot_override = Keyword.get(opts, :slot)

    {network_scope_id, agent_id} =
      case slot_override do
        %{network_scope_id: ns, authenticated_agent_id: agent} ->
          {ns, agent}

        nil ->
          {Keyword.get_lazy(opts, :network_scope_id, fn -> Common.random_uuid(4) end),
           Keyword.get(opts, :agent_id, "agent-#{System.unique_integer([:positive])}")}
      end

    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(network_scope_id, actor)
    network_scope_id = Ecto.UUID.dump!(partition.id)
    Common.ensure_agent!(agent_id, partition, actor)

    spool_id =
      case slot_override do
        %{spool_id: spool_id} -> spool_id
        nil -> Keyword.get_lazy(opts, :spool_id, fn -> Common.random_uuid(7) end)
      end

    sequence =
      case slot_override do
        %{sequence: sequence} -> sequence
        nil -> Keyword.get(opts, :sequence, 1)
      end

    slot = %{
      network_scope_id: network_scope_id,
      authenticated_agent_id: agent_id,
      spool_id: spool_id,
      sequence: sequence
    }

    event_id =
      Keyword.get_lazy(opts, :event_id, fn ->
        Ecto.UUID.dump!(ExecutionSlots.mint_id(DateTime.utc_now()))
      end)

    host_octet = Keyword.get(opts, :host_octet, 1)

    group =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "edge-#{System.unique_integer([:positive])}",
          partition: partition.slug,
          enabled: false,
          interval: "15m",
          agent_ids: [agent_id],
          static_targets: Keyword.get(opts, :targets, ["192.0.2.#{host_octet}"]),
          sweep_modes: ["icmp", "tcp_connect"],
          ports: [443]
        },
        actor: actor
      )
      |> Ash.create!()

    {:ok, assignment} = ProducerAssignments.ensure(group.id, agent_id, partition.id)
    <<event_ms::48, _::80>> = event_id
    now = DateTime.from_unix!(event_ms, :millisecond)

    {:ok, execution_slot} =
      ExecutionSlots.schedule(assignment, now, DateTime.shift(now, minute: 15),
        targets: group.static_targets,
        check_set_sha256: HashGrammar.check_set_digest([{1, 1, 0}, {3, 2, 443}]),
        lease_id: Ash.UUID.generate()
      )

    execution_id = Ecto.UUID.dump!(execution_slot.id)
    key = IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
    # --- fixture construction -------------------------------------------------
    {:ok, [source]} = LeaseCapabilities.source_authorizations(assignment, execution_slot, key)

    contract = %{
      contract_id: "serviceradar.sweep.observation",
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 10_000,
      max_projected_write_bytes: 20_480_000
    }

    {:ok, production} =
      LeaseCapabilities.production_capability(assignment, [execution_slot], contract, key, now)

    {:production, claims} = production.claims

    batch = %SweepObservationBatchV1{
      execution_id: execution_id,
      sweep_group_id: Ecto.UUID.dump!(group.id),
      execution_shard: 0,
      assignment_epoch: 1,
      batch_sequence: 1,
      observed_at_unix_nano: DateTime.to_unix(now, :nanosecond),
      execution_plan_id: Ecto.UUID.dump!(execution_slot.plan_id),
      execution_plan_sha256: execution_slot.plan_sha256,
      target_range_id: source.scope_id,
      target_range_sha256: source.scope_sha256,
      availability_policy_id: "any-success-v1",
      tested_checks: [
        %SweepTestV1{mode: :SWEEP_MODE_ICMP, protocol: :TRANSPORT_PROTOCOL_ICMP, port: 0},
        %SweepTestV1{mode: :SWEEP_MODE_TCP_CONNECT, protocol: :TRANSPORT_PROTOCOL_TCP, port: 443}
      ],
      configured_mode_bits: 5,
      source: :SWEEP_EXECUTION_SOURCE_SCHEDULED_SWEEP,
      hosts: [
        %SweepHostObservationV1{
          address: <<192, 0, 2, host_octet>>,
          hostname: "host#{host_octet}.example.com",
          result_mode_bits: 5,
          mode_revision: 1,
          icmp: %SweepIcmpSummaryV1{
            outcome: :SWEEP_MODE_OUTCOME_SUCCESS,
            target_reached: true,
            sent: 1,
            received: 1
          },
          tcp: %SweepTcpSummaryV1{
            outcome: :SWEEP_MODE_OUTCOME_SUCCESS,
            tested_count: 1,
            open_count: 1
          },
          open_ports: [
            %SweepOpenPortV1{tested_check_index: 1, service: "https"}
          ]
        }
      ]
    }

    payload = SweepObservationBatchV1.encode(batch)
    payload_sha256 = :crypto.hash(:sha256, payload)

    producer_context = %EdgeProducerContext{
      origin_kind: :EDGE_ORIGIN_KIND_AGENT,
      origin_principal_id: agent_id,
      producer_instance_id: agent_id,
      producer_assignment_id: Ecto.UUID.dump!(assignment.id),
      authority_epoch: assignment.authority_epoch,
      run_id: Ecto.UUID.dump!(execution_slot.lease_id),
      run_shard: 0,
      scope_id: claims.scope_id,
      scope_sha256: claims.scope_sha256,
      package_id: claims.package_id,
      package_sha256: claims.package_sha256
    }

    record = %EdgeRecordV1{
      event_id: event_id,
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
      source_authorization: source,
      production_capability: production,
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      encoded_size: byte_size(payload),
      uncompressed_size: byte_size(payload),
      payload_sha256: payload_sha256,
      producer_context: producer_context,
      route_profile: :EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1,
      traffic_class: :EDGE_RECORD_TRAFFIC_CLASS_BULK,
      network_scope_id: network_scope_id,
      projected_row_count: length(ProjectionRows.sweep(batch)),
      projected_write_bytes: 0,
      cost_model_version: 1,
      payload: payload
    }

    Common.encode_frame(record, batch, slot, opts)
  end
end
