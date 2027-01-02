defmodule ServiceRadar.Edge.ProjectionWatermarkTest do
  use ExUnit.Case, async: false

  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Agent.Addon.V1.TelemetrySource
  alias ServiceRadar.Edge.ContractCatalog
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.ProjectionWatermark
  alias ServiceRadar.Edge.Projectors.TelemetryBatch, as: TelemetryBatchProjector
  alias ServiceRadar.Edge.Projectors.WasmPluginResult
  alias ServiceRadar.Edge.SweepProjection
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.PluginContractPayloadV1
  alias Serviceradar.Edge.V1.PluginResultProvenanceV1
  alias Serviceradar.Edge.V1.SweepHostObservationV1
  alias Serviceradar.Edge.V1.SweepObservationBatchV1
  alias Serviceradar.Edge.V1.WasmPluginResultBatchV1
  alias Serviceradar.Edge.V1.WasmPluginResultItemV1
  alias ServiceRadar.EventWriter.Processors.Mtr, as: MtrProcessor
  alias ServiceRadar.Infrastructure.Partition
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch

  @moduletag :db_free

  @event_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000401")
  @assignment_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000402")
  @scope_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000403")
  @execution_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000404")

  defmodule FakeWatermarkRepo do
    @moduledoc false

    def start(initial \\ %{}) do
      {:ok, pid} = Agent.start_link(fn -> initial end)
      Process.put({__MODULE__, :pid}, pid)
      pid
    end

    def get_all do
      Agent.get(Process.get({__MODULE__, :pid}), & &1)
    end

    def query!(sql, [contract_id, contract_version, scope_id, assignment_id]) do
      assert sql =~ "platform.edge_projection_watermarks"
      key = {contract_id, contract_version, scope_id, assignment_id}

      case Agent.get(Process.get({__MODULE__, :pid}), &Map.fetch(&1, key)) do
        {:ok, ts} -> %{rows: [[ts]]}
        :error -> %{rows: []}
      end
    end

    def query!(sql, [contract_id, contract_version, scope_id, assignment_id, produced_at]) do
      assert sql =~ "platform.edge_projection_watermarks"
      assert sql =~ "GREATEST"
      key = {contract_id, contract_version, scope_id, assignment_id}

      newest =
        Agent.get_and_update(Process.get({__MODULE__, :pid}), fn state ->
          next =
            case Map.fetch(state, key) do
              {:ok, existing} ->
                if DateTime.after?(produced_at, existing), do: produced_at, else: existing

              :error ->
                produced_at
            end

          {next, Map.put(state, key, next)}
        end)

      %{rows: [[newest]]}
    end
  end

  defmodule FakeSweepRepo do
    @moduledoc false

    def one(%Ecto.Query{from: %{source: {"sweep_producer_assignments", _}}}) do
      raise "sweep_producer_assignments must not be queried for a late PRIMARY sweep observation"
    end

    def one(%Ecto.Query{from: %{source: {"sweep_execution_slots", _}}}) do
      nil
    end
  end

  defp base_record(contract_id, contract_version \\ 1) do
    %EdgeRecordV1{
      event_id: @event_id,
      network_scope_id: @scope_id,
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      output_contract: %EdgeOutputContractRef{
        contract_id: contract_id,
        contract_version: contract_version
      },
      producer_context: %EdgeProducerContext{
        origin_principal_id: "agent-late-test",
        producer_assignment_id: @assignment_id,
        authority_epoch: 2
      }
    }
  end

  test "every catalog contract has a valid projection_mode matching Decision 7" do
    for %{ref: ref} <- ContractCatalog.entries() do
      assert {:ok, mode} = ContractCatalog.projection_mode(ref)
      assert mode in [:current_state_only, :mixed, :time_series_only]
    end

    assert :error = ContractCatalog.projection_mode({"serviceradar.unknown.contract", 1})

    for id <- [
          "serviceradar.mapper.devices.batch",
          "serviceradar.mapper.interfaces.batch",
          "serviceradar.mapper.topology.batch",
          "serviceradar.mapper.l2_inventory.snapshot",
          "serviceradar.mapper.routing.snapshot",
          "serviceradar.netprobe.discovery.batch",
          "serviceradar.sync.page.batch",
          "serviceradar.workload_identity.snapshot",
          "serviceradar.k8s.public_endpoints.snapshot",
          "serviceradar.endpoint_inventory.scan",
          "serviceradar.bumblebee.scan"
        ] do
      assert ContractCatalog.projection_mode({id, 1}) == {:ok, :current_state_only}
    end

    for id <- [
          "serviceradar.sweep.observation",
          "serviceradar.sweep.unleased_results",
          "serviceradar.mtr.scheduled_trace",
          "serviceradar.plugin_results.batch",
          "serviceradar.telemetry.batch"
        ] do
      assert ContractCatalog.projection_mode({id, 1}) == {:ok, :mixed}
    end

    for id <- [
          "serviceradar.metrics.batch",
          "serviceradar.otlp.relay",
          "serviceradar.netprobe.flow_attribution",
          "serviceradar.edge.recovery_control",
          "serviceradar.addon.record"
        ] do
      assert ContractCatalog.projection_mode({id, 1}) == {:ok, :time_series_only}
    end
  end

  test "OutputGrants.authorize_record/2 bypasses current-grant lookup for late PRIMARY deliveries" do
    record = base_record("serviceradar.mapper.devices.batch")
    assert :ok = OutputGrants.authorize_record(record, true)
  end

  test "ProjectionWatermark tracks newest_produced_at per 4-part key and flags strictly older records" do
    FakeWatermarkRepo.start()

    record = base_record("serviceradar.mapper.devices.batch", 1)
    other_version = base_record("serviceradar.mapper.devices.batch", 2)

    day3 = ~U[2026-11-10 00:00:00.000000Z]
    day4 = ~U[2026-11-11 00:00:00.000000Z]
    day5 = ~U[2026-11-12 00:00:00.000000Z]

    refute ProjectionWatermark.superseded?(FakeWatermarkRepo, record, day5)
    refute ProjectionWatermark.upsert_and_check!(FakeWatermarkRepo, record, day5)

    assert ProjectionWatermark.superseded?(FakeWatermarkRepo, record, day3)
    assert ProjectionWatermark.upsert_and_check!(FakeWatermarkRepo, record, day3)

    # Equal timestamp is not superseded.
    refute ProjectionWatermark.superseded?(FakeWatermarkRepo, record, day5)
    refute ProjectionWatermark.upsert_and_check!(FakeWatermarkRepo, record, day5)

    # Different contract_version has its own independent watermark.
    refute ProjectionWatermark.superseded?(FakeWatermarkRepo, other_version, day4)
    refute ProjectionWatermark.upsert_and_check!(FakeWatermarkRepo, other_version, day4)

    watermarks = FakeWatermarkRepo.get_all()
    assert watermarks[{"serviceradar.mapper.devices.batch", 1, @scope_id, @assignment_id}] == day5
    assert watermarks[{"serviceradar.mapper.devices.batch", 2, @scope_id, @assignment_id}] == day4
  end

  test "TelemetryBatch skips check_grant_fn when late_primary? and skips topology when apply_current_state? is false" do
    metric_batch = %MetricBatch{
      schema_version: "serviceradar.metric.v1",
      metrics: [%Metric{name: "synthetic_gauge", metric_type: "gauge"}]
    }

    snapshot =
      ~s({"schema_version":1,"generated_at":"2026-11-27T00:00:00Z","nodes":[{"id":"asn:64496","kind":"ASN"}],"edges":[]})

    batch = %TelemetryBatch{
      source: %TelemetrySource{
        source_type: "horizon-feed",
        source_instance: "assignment-1",
        metadata: %{
          "serviceradar.producer_type" => "plugin",
          "serviceradar.producer_id" => "assignment-1"
        }
      },
      records: [
        %TelemetryRecord{
          event_id: "m-1",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS,
          payload: MetricBatch.encode(metric_batch)
        },
        %TelemetryRecord{
          event_id: "t-1",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1,
          payload: snapshot
        }
      ]
    }

    body = TelemetryBatch.encode(batch)

    record = %{
      base_record("serviceradar.telemetry.batch")
      | payload: body,
        projected_row_count: 2
    }

    assert {:ok, decoded} = TelemetryBatchProjector.decode(record)
    parent = self()

    request_fn = fn subject, _payload, _opts ->
      send(parent, {:published, subject})
      {:ok, %{body: ~s({"stream":"TEST","seq":1})}}
    end

    opts = [
      late_primary?: true,
      apply_current_state?: false,
      check_grant_fn: fn _, _, _, _, _ ->
        raise "check_grant_fn must not run for late_primary?"
      end,
      partition_lookup_fn: fn _scope_id -> {:ok, %Partition{slug: "default"}} end,
      request: request_fn
    ]

    assert :ok = TelemetryBatchProjector.publish(record, decoded, opts)
    assert_received {:published, "metrics.timeseries.gauge.synthetic_gauge"}
    refute_received {:published, "serviceradar.horizon.topology.snapshot"}
  end

  test "WasmPluginResult skips check_grant_fn when late_primary? and settles inventory batch when apply_current_state? is false" do
    provenance = %PluginResultProvenanceV1{
      assignment_id: Ecto.UUID.load!(@assignment_id),
      plugin_id: "synthetic-camera",
      plugin_package_id: "pkg-synthetic-camera",
      plugin_version: "1.0.0",
      content_hash: String.duplicate("cd", 32)
    }

    item = %WasmPluginResultItemV1{
      schema_version: 1,
      status: :PLUGIN_RESULT_STATUS_OK,
      summary: "inventory batch (1 camera descriptor)",
      observed_at_unix_nano: DateTime.to_unix(~U[2026-11-10 12:00:00Z], :nanosecond),
      service_name: "Synthetic Camera",
      service_type: "plugin-inventory-batch",
      camera_descriptors: [
        %PluginContractPayloadV1{
          schema: "serviceradar.camera_descriptor.v1",
          schema_version: 1,
          payload_json: ~s({"camera_id":"cam-synth-1"})
        }
      ]
    }

    batch = %WasmPluginResultBatchV1{provenance: provenance, results: [item]}
    body = WasmPluginResultBatchV1.encode(batch)

    record = %{
      base_record("serviceradar.plugin_results.batch")
      | payload: body,
        projected_row_count: 1
    }

    assert {:ok, decoded} = WasmPluginResult.decode(record)

    opts = [
      late_primary?: true,
      apply_current_state?: false,
      check_grant_fn: fn _, _, _, _, _ ->
        raise "check_grant_fn must not run for late_primary?"
      end,
      partition_lookup_fn: fn _scope_id -> {:ok, %Partition{slug: "default"}} end,
      agent_lookup_fn: fn _agent_id -> {:ok, nil} end
    ]

    assert {:settled, :superseded_by_newer_state} =
             WasmPluginResult.publish(record, decoded, opts)
  end

  test "SweepProjection skips assignment-at-epoch check for late PRIMARY while keeping slot checks" do
    record = base_record("serviceradar.sweep.observation")

    batch = %SweepObservationBatchV1{
      execution_id: @execution_id,
      availability_policy_id: "any-success-v1",
      configured_mode_bits: 1,
      hosts: [%SweepHostObservationV1{address: <<192, 0, 2, 1>>, result_mode_bits: 1}]
    }

    assert {:error, :sweep_slot_not_found} =
             SweepProjection.project(FakeSweepRepo, record, batch, late_primary?: true)
  end

  test "Mtr.persist_outside_ledger skips graph projection when skip_graph is true" do
    assert :ok =
             MtrProcessor.persist_outside_ledger(
               [%{payload: %{}, status: %{}, broadcast: nil}],
               starrocks_enabled: false,
               skip_graph: true,
               rows: fn _, _ -> raise "rows/2 must not run when graph projection is skipped" end,
               project: fn _, _ -> raise "project/2 must not run when skip_graph is true" end
             )
  end
end
