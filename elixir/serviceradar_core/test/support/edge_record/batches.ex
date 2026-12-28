defmodule ServiceRadar.TestSupport.EdgeRecord.Batches do
  @moduledoc false

  alias ServiceRadar.Actors.SystemActor
  alias Serviceradar.Agent.Addon.V1.TelemetryBatch, as: AddonTelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Agent.Addon.V1.TelemetrySource
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.OutputGrants
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.PluginResultProvenanceV1
  alias Serviceradar.Edge.V1.WasmPluginResultBatchV1
  alias Serviceradar.Edge.V1.WasmPluginResultItemV1
  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ExecutionSlots
  alias ServiceRadar.TestSupport.EdgeRecord.Common

  @metrics_contract "serviceradar.metrics.batch"
  @telemetry_contract "serviceradar.telemetry.batch"
  @plugin_results_contract "serviceradar.plugin_results.batch"

  def build_metrics_frame do
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor)

    {:ok, grant} = OutputGrants.reconcile(agent_id, @metrics_contract, partition.id)
    key = IssuerKey.from_seed(:binary.copy(<<0x5A>>, 32))
    now = DateTime.utc_now()

    contract = %{
      contract_id: @metrics_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "metrics-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 10_000,
      max_projected_write_bytes: 20_480_000
    }

    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims
    observed = DateTime.to_unix(now, :nanosecond)

    batch = %MetricBatch{
      schema_version: "serviceradar.metric.v1",
      resource: %MetricResource{agent_id: "agent-claimed-by-body", service_name: "sysmon"},
      ingest_identity: %IngestIdentity{source: "sysmon-metrics", producer_kind: "agent-sysmon"},
      metrics: [
        sysmon_metric("cpu_usage_percent", 12.5, observed),
        sysmon_metric("cpu_usage_percent", 13.0, observed)
      ]
    }

    payload = MetricBatch.encode(batch)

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
      projected_row_count: length(batch.metrics),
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
    |> Common.encode_frame(batch, slot)
    |> Map.merge(%{agent_id: agent_id, partition_id: partition.id})
  end

  def metrics_telemetry_record(schema_version \\ "serviceradar.metric.v1") do
    metric_batch = %MetricBatch{
      schema_version: schema_version,
      resource: %MetricResource{gateway_id: "guest-claimed-gateway"},
      metrics: [
        %Metric{
          name: "dns_rpz_hits_total",
          metric_type: "dns",
          kind: :METRIC_KIND_SUM,
          points: [%MetricPoint{value: 3.0, observed_at_unix_nano: 1_000}]
        }
      ]
    }

    %TelemetryRecord{
      payload_kind: :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS,
      payload: MetricBatch.encode(metric_batch)
    }
  end

  def build_telemetry_frame(records, opts \\ []) do
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor)

    {:ok, grant} = OutputGrants.reconcile(agent_id, @telemetry_contract, partition.id)

    metadata =
      if Keyword.get(opts, :stamp, true) do
        %{
          "serviceradar.producer_type" => Keyword.get(opts, :producer_type, "plugin"),
          "serviceradar.producer_id" => Keyword.get(opts, :producer_id, "assignment-telemetry-1")
        }
      else
        %{}
      end

    batch = %AddonTelemetryBatch{
      source: %TelemetrySource{metadata: metadata},
      records: records,
      counters: Keyword.get(opts, :counters)
    }

    payload = AddonTelemetryBatch.encode(batch)
    key = IssuerKey.from_seed(:binary.copy(<<0x5B>>, 32))
    now = DateTime.shift(DateTime.utc_now(), second: 1)

    contract = %{
      contract_id: @telemetry_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "telemetry-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 10_000,
      max_projected_write_bytes: 81_920_000
    }

    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims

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
      projected_write_bytes: length(records) * 8_192,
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
    |> Common.encode_frame(batch, slot)
    |> Map.merge(%{agent_id: agent_id, partition_id: partition.id})
  end

  def plugin_result_agent!(capabilities \\ []) do
    actor = SystemActor.system(:edge_record_test)
    partition = Common.partition!(Common.random_uuid(4), actor)
    agent_id = "agent-#{System.unique_integer([:positive])}"
    Common.ensure_agent!(agent_id, partition, actor, capabilities)
    {agent_id, partition}
  end

  def proxmox_result_item do
    details = %{
      "schema" => "serviceradar.proxmox_enrichment.v1",
      "targets" => [
        %{
          "cluster" => [%{"type" => "cluster", "id" => "lab01", "name" => "lab01"}],
          "nodes" => [%{"node" => "pve01", "status" => "online"}],
          "guests" => []
        }
      ]
    }

    %{
      plugin_result_item("proxmox-inventory")
      | details: Jason.encode!(details),
        labels: %{"assignment_id" => Ecto.UUID.generate(), "plugin_id" => "proxmox-inventory"}
    }
  end

  def plugin_result_item(name) do
    %WasmPluginResultItemV1{
      schema_version: 1,
      status: :PLUGIN_RESULT_STATUS_OK,
      summary: "synthetic plugin result healthy",
      service_name: name,
      service_type: "plugin",
      observed_at_unix_nano:
        DateTime.utc_now() |> DateTime.shift(second: -30) |> DateTime.to_unix(:nanosecond)
    }
  end

  def plugin_service_names(agent_id) do
    List.flatten(
      Repo.query!(
        "SELECT DISTINCT service_name FROM platform.service_status WHERE agent_id = $1 ORDER BY service_name",
        [
          agent_id
        ]
      ).rows
    )
  end

  def plugin_service_row_count(agent_id) do
    [[count]] =
      Repo.query!("SELECT count(*) FROM platform.service_status WHERE agent_id = $1", [agent_id]).rows

    count
  end

  def build_plugin_result_frame(items, opts \\ []) do
    partition =
      Keyword.get_lazy(opts, :partition, fn ->
        Common.partition!(Common.random_uuid(4), SystemActor.system(:edge_record_test))
      end)

    agent_id = Keyword.get(opts, :agent_id, "agent-#{System.unique_integer([:positive])}")

    if !Keyword.has_key?(opts, :agent_id) do
      Common.ensure_agent!(agent_id, partition, SystemActor.system(:edge_record_test))
    end

    {:ok, grant} = OutputGrants.reconcile(agent_id, @plugin_results_contract, partition.id)

    provenance =
      case Keyword.get(opts, :provenance, :default) do
        nil ->
          nil

        :default ->
          %PluginResultProvenanceV1{
            assignment_id: Keyword.get(opts, :assignment_id, "assignment-plugin-results-1"),
            plugin_id: Keyword.get(opts, :plugin_id, "synthetic-edge-check"),
            plugin_package_id: "pkg-synthetic-1",
            plugin_version: "1.0.0",
            content_hash: String.duplicate("ab", 32)
          }
      end

    batch = %WasmPluginResultBatchV1{provenance: provenance, results: items}
    payload = WasmPluginResultBatchV1.encode(batch)
    now = DateTime.utc_now()

    contract = %{
      contract_id: @plugin_results_contract,
      contract_version: 1,
      contract_bundle_sha256: :crypto.hash(:sha256, "plugin-results-bundle"),
      registry_epoch: 1,
      registry_snapshot_sha256: :crypto.hash(:sha256, "registry"),
      cost_model_version: 1,
      max_projected_row_count: 10_000,
      max_projected_write_bytes: 163_840_000
    }

    key = IssuerKey.from_seed(:binary.copy(<<0x5B>>, 32))
    production = OutputGrants.production_capability(grant, contract, key, now)
    {:production, claims} = production.claims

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
      projected_row_count: length(items),
      projected_write_bytes: length(items) * 16_384,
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
    |> Common.encode_frame(batch, slot)
    |> Map.merge(%{agent_id: agent_id, partition_id: partition.id})
  end

  defp sysmon_metric(name, value, observed) do
    %Metric{
      name: name,
      metric_type: "cpu",
      kind: :METRIC_KIND_GAUGE,
      points: [%MetricPoint{value: value, observed_at_unix_nano: observed}]
    }
  end
end
