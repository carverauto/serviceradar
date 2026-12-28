defmodule ServiceRadar.TestSupport.EdgeRecord.Flows do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias Serviceradar.Agent.Addon.V1.OtlpRelayFrame
  alias Serviceradar.Agent.Addon.V1.TelemetryBatch, as: AddonTelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryCounters
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Agent.Addon.V1.TelemetrySource
  alias Serviceradar.Agent.Netprobe.V1.FlowAttributionEvent
  alias Serviceradar.Agent.Netprobe.V1.FlowAttributionEventBatch
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.SweepJobs.ExecutionSlots
  alias ServiceRadar.TestSupport.EdgeRecord.Common

  @flow_attribution_contract "serviceradar.netprobe.flow_attribution"
  @otlp_relay_contract "serviceradar.otlp.relay"

  def build_flow_attribution_frame(opts \\ []) do
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor)

    {:ok, grant} =
      OutputGrants.reconcile(agent_id, @flow_attribution_contract, partition.id)

    key = IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
    now = DateTime.utc_now()

    contract = %{
      contract_id: @flow_attribution_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "flow-attribution-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 4_096,
      max_projected_write_bytes: 4_096 * 983_029
    }

    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims
    observed = DateTime.to_unix(now, :nanosecond)

    batch = %FlowAttributionEventBatch{
      batch_start_unix_nano: Keyword.get(opts, :batch_start_unix_nano, observed - 1_000_000),
      batch_end_unix_nano: Keyword.get(opts, :batch_end_unix_nano, observed),
      dropped_since_last: Keyword.get(opts, :dropped_since_last, 7),
      events: [
        %FlowAttributionEvent{
          local_ip: "192.0.2.10",
          local_port: 41_234,
          remote_ip: "198.51.100.20",
          remote_port: 443,
          transport_protocol: "tcp",
          pid: 1_234,
          comm: "synthetic-client",
          redacted_cmdline: ["/usr/bin/synthetic-client", "--target", "https://example.com"],
          uid: 1_000,
          observed_at_unix_nano: observed
        },
        %FlowAttributionEvent{
          local_ip: "192.0.2.10",
          local_port: 53_100,
          remote_ip: "198.51.100.53",
          remote_port: 53,
          transport_protocol: "udp",
          pid: 2_345,
          comm: "synthetic-resolver",
          redacted_cmdline: ["/usr/sbin/synthetic-resolver"],
          uid: 101,
          observed_at_unix_nano: observed
        }
      ]
    }

    payload = FlowAttributionEventBatch.encode(batch)
    row_count = length(batch.events)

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
      projected_row_count: row_count,
      projected_write_bytes: row_count * 983_029,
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
      partition_slug: partition.slug
    })
  end

  def build_otlp_relay_frame(opts \\ []) do
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor)

    {:ok, grant} = OutputGrants.reconcile(agent_id, @otlp_relay_contract, partition.id)
    key = IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
    now = DateTime.utc_now()

    contract = %{
      contract_id: @otlp_relay_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "otlp-relay-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 1_024,
      max_projected_write_bytes: 524_288
    }

    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims

    default_records = [
      %TelemetryRecord{
        event_id: "otlp-rec-1",
        payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
        payload: "trace-chunk-bytes",
        metadata: %{"agent_id" => "spoofed-agent", "partition" => "spoofed-partition"}
      },
      %TelemetryRecord{
        event_id: "otlp-rec-2",
        payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_LOGS,
        payload: "log-chunk-bytes"
      },
      %TelemetryRecord{
        event_id: "otlp-rec-3",
        payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_METRICS,
        payload: "metric-chunk-bytes"
      },
      %TelemetryRecord{
        event_id: "otlp-rec-4",
        payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_DERIVED_METRIC,
        payload: "derived-chunk-bytes"
      }
    ]

    records = Keyword.get(opts, :records, default_records)

    frame = %OtlpRelayFrame{
      relay_id: Keyword.get(opts, :relay_id, 42),
      batch: %AddonTelemetryBatch{
        source: %TelemetrySource{
          source_type: "otlp",
          source_instance: "otel-addon",
          metadata: %{"agent_id" => "spoofed-agent", "partition" => "spoofed-partition"}
        },
        counters: %TelemetryCounters{
          received: 14,
          filtered: 2,
          emitted: 12,
          dropped: 3,
          queue_depth: 5
        },
        records: records
      }
    }

    payload = OtlpRelayFrame.encode(frame)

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
      projected_row_count: length(records),
      projected_write_bytes: byte_size(payload),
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
    |> Common.encode_frame(frame, slot, opts)
    |> Map.merge(%{
      agent_id: agent_id,
      partition_id: partition.id,
      partition_slug: partition.slug
    })
  end
end
