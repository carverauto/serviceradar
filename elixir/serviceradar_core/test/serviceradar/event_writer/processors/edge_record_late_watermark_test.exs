defmodule ServiceRadar.EventWriter.Processors.EdgeRecordLateWatermarkTest do
  use ExUnit.Case, async: false

  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Agent.Addon.V1.TelemetrySource
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.LateAdmission
  alias ServiceRadar.Edge.PublicationIdentity
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.MapperDeviceBatchV1
  alias Serviceradar.Edge.V1.MapperDeviceRecordV1
  alias ServiceRadar.EventWriter.Processors.EdgeRecord
  alias ServiceRadar.Infrastructure.Partition
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch

  @moduletag :db_free

  @agent "agent-late-watermark-synthetic"
  @scope_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000501")
  @assignment_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000502")
  @spool_id <<0x0190_0000_0001::48, 7::4, 0x0AB::12, 2::2, 0x0503::62>>
  @now ~U[2026-11-10 12:00:00.000000Z]
  @day 86_400

  defmodule FakeLedgerRepo do
    @moduledoc false

    def start(initial_watermarks \\ %{}) do
      {:ok, pid} =
        Agent.start_link(fn ->
          %{
            slots: %{},
            ledger: %{},
            watermarks: initial_watermarks
          }
        end)

      Process.put({__MODULE__, :pid}, pid)
      pid
    end

    def state do
      Agent.get(Process.get({__MODULE__, :pid}), & &1)
    end

    def transaction(fun) when is_function(fun, 0) do
      {:ok, fun.()}
    catch
      {:rollback, reason} -> {:error, reason}
    end

    def rollback(reason), do: throw({:rollback, reason})

    def query!(sql, params) do
      cond do
        String.contains?(sql, "platform.edge_authority_history") ->
          %{rows: [[false]]}

        String.contains?(sql, "INSERT INTO platform.edge_delivery_slots") ->
          insert_slot(params)

        String.contains?(sql, "INSERT INTO platform.event_ledger") ->
          insert_ledger(params)

        String.contains?(
          sql,
          "SELECT semantic_envelope_sha256, record_sha256 FROM platform.event_ledger"
        ) ->
          select_ledger(params)

        String.contains?(sql, "SELECT newest_produced_at") ->
          select_watermark(params)

        String.contains?(sql, "INSERT INTO platform.edge_projection_watermarks") ->
          upsert_watermark(params)

        true ->
          raise "unexpected SQL in FakeLedgerRepo: #{sql}"
      end
    end

    defp insert_slot([scope, agent, spool, seq, sha, event_id, semantic_sha]) do
      key = {scope, agent, spool, seq}

      Agent.get_and_update(Process.get({__MODULE__, :pid}), fn st ->
        case Map.fetch(st.slots, key) do
          :error ->
            entry = %{sha: sha, event_id: event_id, semantic_sha: semantic_sha}
            {%{rows: [[true]]}, %{st | slots: Map.put(st.slots, key, entry)}}

          {:ok, %{sha: ^sha}} ->
            {%{rows: [[false]]}, st}

          {:ok, _other} ->
            {%{rows: []}, st}
        end
      end)
    end

    defp insert_ledger([
           scope,
           event_id,
           semantic_sha,
           record_sha,
           admission,
           late_produced_at,
           late_publication,
           late_reason,
           late_issuer_key_id,
           late_gateway_id
         ]) do
      key = {scope, event_id}

      Agent.get_and_update(Process.get({__MODULE__, :pid}), fn st ->
        case Map.fetch(st.ledger, key) do
          :error ->
            row = %{
              semantic_sha: semantic_sha,
              record_sha: record_sha,
              admission: admission,
              late_produced_at: late_produced_at,
              late_publication: late_publication,
              late_reason: late_reason,
              late_grant_issuer_key_id: late_issuer_key_id,
              late_gateway_id: late_gateway_id
            }

            {%{rows: [[true]]}, %{st | ledger: Map.put(st.ledger, key, row)}}

          {:ok, %{semantic_sha: ^semantic_sha}} ->
            {%{rows: [[false]]}, st}

          {:ok, _other} ->
            {%{rows: []}, st}
        end
      end)
    end

    defp select_ledger([scope, event_id]) do
      case Agent.get(Process.get({__MODULE__, :pid}), &Map.fetch(&1.ledger, {scope, event_id})) do
        {:ok, row} -> %{rows: [[row.semantic_sha, row.record_sha]]}
        :error -> %{rows: []}
      end
    end

    defp select_watermark([contract_id, contract_version, scope, assignment_id]) do
      key = {contract_id, contract_version, scope, assignment_id}

      case Agent.get(Process.get({__MODULE__, :pid}), &Map.fetch(&1.watermarks, key)) do
        {:ok, ts} -> %{rows: [[ts]]}
        :error -> %{rows: []}
      end
    end

    defp upsert_watermark([contract_id, contract_version, scope, assignment_id, produced_at]) do
      key = {contract_id, contract_version, scope, assignment_id}

      newest =
        Agent.get_and_update(Process.get({__MODULE__, :pid}), fn st ->
          next =
            case Map.fetch(st.watermarks, key) do
              {:ok, existing} ->
                if DateTime.after?(produced_at, existing), do: produced_at, else: existing

              :error ->
                produced_at
            end

          {next, %{st | watermarks: Map.put(st.watermarks, key, next)}}
        end)

      %{rows: [[newest]]}
    end
  end

  setup do
    key = IssuerKey.from_seed(:binary.copy(<<0x42>>, 32))
    cache_key = {IssuerKey, :key}
    previous = :persistent_term.get(cache_key, :missing)
    :persistent_term.put(cache_key, key)

    on_exit(fn ->
      case previous do
        :missing -> :persistent_term.erase(cache_key)
        other -> :persistent_term.put(cache_key, other)
      end
    end)

    %{key: key}
  end

  defp at(days_ago), do: DateTime.shift(@now, second: -days_ago * @day)

  defp event_id(%DateTime{} = produced_at, rand) do
    millis = DateTime.to_unix(produced_at, :millisecond)
    <<millis::48, 7::4, 0x234::12, 2::2, rand::62>>
  end

  defp telemetry_record(produced_at, seq, rand) do
    metric_batch = %MetricBatch{
      schema_version: "serviceradar.metric.v1",
      metrics: [%Metric{name: "synth_late_metric", metric_type: "gauge"}]
    }

    snapshot =
      ~s({"schema_version":1,"generated_at":"2026-11-10T00:00:00Z","nodes":[{"id":"asn:64496","kind":"ASN"}],"edges":[]})

    batch = %TelemetryBatch{
      source: %TelemetrySource{
        source_type: "horizon-feed",
        source_instance: "assignment-synth-1",
        metadata: %{
          "serviceradar.producer_type" => "plugin",
          "serviceradar.producer_id" => "assignment-synth-1"
        }
      },
      records: [
        %TelemetryRecord{
          event_id: "m-#{seq}",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS,
          payload: MetricBatch.encode(metric_batch)
        },
        %TelemetryRecord{
          event_id: "t-#{seq}",
          payload_kind: :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1,
          payload: snapshot
        }
      ]
    }

    body = TelemetryBatch.encode(batch)
    eid = event_id(produced_at, rand)

    %EdgeRecordV1{
      event_id: eid,
      network_scope_id: @scope_id,
      semantic_envelope_sha256: :crypto.hash(:sha256, "sem-#{seq}"),
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      projected_row_count: 2,
      payload: body,
      output_contract: %EdgeOutputContractRef{
        contract_id: "serviceradar.telemetry.batch",
        contract_version: 1
      },
      producer_context: %EdgeProducerContext{
        origin_principal_id: @agent,
        producer_assignment_id: @assignment_id,
        authority_epoch: 3
      }
    }
  end

  defp mapper_devices_record(produced_at, seq, rand) do
    batch = %MapperDeviceBatchV1{
      agent_id: @agent,
      devices: [%MapperDeviceRecordV1{ip: "192.0.2.10", agent_id: @agent, partition: "default"}]
    }

    body = MapperDeviceBatchV1.encode(batch)
    eid = event_id(produced_at, rand)

    %EdgeRecordV1{
      event_id: eid,
      network_scope_id: @scope_id,
      semantic_envelope_sha256: :crypto.hash(:sha256, "mapper-#{seq}"),
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      projected_row_count: 1,
      payload: body,
      output_contract: %EdgeOutputContractRef{
        contract_id: "serviceradar.mapper.devices.batch",
        contract_version: 1
      },
      producer_context: %EdgeProducerContext{
        origin_principal_id: @agent,
        producer_assignment_id: @assignment_id,
        authority_epoch: 3
      }
    }
  end

  defp encode_live_delivery(record, seq) do
    record_bytes = EdgeRecordV1.encode(record)
    record_sha256 = :crypto.hash(:sha256, record_bytes)

    slot = %{
      network_scope_id: @scope_id,
      authenticated_agent_id: @agent,
      spool_id: @spool_id,
      sequence: seq
    }

    {:ok, msg_id} =
      PublicationIdentity.nats_msg_id(slot, record.semantic_envelope_sha256, record_sha256)

    {:ok, del_id} = PublicationIdentity.delivery_id(slot)

    {:ok, provenance} =
      PublicationIdentity.transport_provenance(%{
        edge: slot,
        delivery_mode: PublicationIdentity.mode_fresh(),
        delivery_proof: nil,
        record_sha256: record_sha256,
        route_map_version: 1
      })

    headers = %{
      "Nats-Msg-Id" => msg_id,
      "Sr-Edge-Delivery-Id" => del_id,
      "Sr-Edge-Transport-Provenance" => provenance,
      PublicationIdentity.header_gateway_id() => "gw-synth-1"
    }

    {record_bytes, record_sha256, headers}
  end

  defp encode_late_primary_delivery(record, seq, key) do
    record_bytes = EdgeRecordV1.encode(record)
    record_sha256 = :crypto.hash(:sha256, record_bytes)

    item = %{
      sequence: seq,
      spool_id: @spool_id,
      event_id: record.event_id,
      record_sha256: record_sha256,
      network_scope_id: @scope_id,
      producer_assignment_id: @assignment_id,
      run_shard: 0,
      authority_epoch: 3,
      registry_epoch: 2
    }

    grant = LateAdmission.grant(item, {:grant, :primary, :admitted}, key, @now)

    {:ok, proof} =
      PublicationIdentity.delivery_proof_digest(grant, PublicationIdentity.mode_late_admission())

    slot = %{
      network_scope_id: @scope_id,
      authenticated_agent_id: @agent,
      spool_id: @spool_id,
      sequence: seq
    }

    {:ok, msg_id} =
      PublicationIdentity.nats_msg_id(slot, record.semantic_envelope_sha256, record_sha256)

    {:ok, del_id} = PublicationIdentity.delivery_id(slot)

    {:ok, provenance} =
      PublicationIdentity.transport_provenance(%{
        edge: slot,
        delivery_mode: PublicationIdentity.mode_late_admission(),
        delivery_proof: proof,
        record_sha256: record_sha256,
        route_map_version: 1
      })

    headers = %{
      "Nats-Msg-Id" => msg_id,
      "Sr-Edge-Delivery-Id" => del_id,
      "Sr-Edge-Transport-Provenance" => provenance,
      PublicationIdentity.header_late_admission_grant() =>
        PublicationIdentity.encode_late_admission_grant(grant),
      PublicationIdentity.header_gateway_id() => "gw-synth-1"
    }

    {record_bytes, record_sha256, headers}
  end

  test "older late PRIMARY current-state-only record settles without calling projector publish/3",
       %{
         key: key
       } do
    day5 = at(1)
    day3 = at(3)
    watermark_key = {"serviceradar.mapper.devices.batch", 1, @scope_id, @assignment_id}
    FakeLedgerRepo.start(%{watermark_key => day5})

    old_record = mapper_devices_record(day3, 1, 101)
    {bytes, _sha, headers} = encode_late_primary_delivery(old_record, 1, key)

    # MapperDevices.publish/3 would touch MapperResultsIngestor/DB if called; settling skips it.
    assert {:ok, :inserted} = EdgeRecord.ingest(bytes, headers, FakeLedgerRepo)

    st = FakeLedgerRepo.state()
    assert st.watermarks[watermark_key] == day5
    row = st.ledger[{@scope_id, old_record.event_id}]
    assert row.admission == "late"
    assert row.late_publication == "primary"
    assert row.late_reason == "admitted"
    assert row.late_grant_issuer_key_id == key.key_id
    assert row.late_gateway_id == "gw-synth-1"
  end

  test "live advances watermark, older late mixed keeps time series only, newer late mixed applies current state",
       %{key: key} do
    FakeLedgerRepo.start()
    watermark_key = {"serviceradar.telemetry.batch", 1, @scope_id, @assignment_id}
    parent = self()

    request_fn = fn subject, _payload, _opts ->
      send(parent, {:published, subject})
      {:ok, %{body: ~s({"stream":"TEST","seq":1})}}
    end

    day3 = at(3)
    day5 = at(1)
    day6 = @now

    base_opts = [
      partition_lookup_fn: fn _scope_id -> {:ok, %Partition{slug: "default"}} end,
      request: request_fn
    ]

    # 1. Live record at day 5 advances watermark and checks current grant.
    live_record = telemetry_record(day5, 1, 201)
    {live_bytes, _sha, live_headers} = encode_live_delivery(live_record, 1)

    live_opts =
      Keyword.put(base_opts, :check_grant_fn, fn _, _, _, _, _ ->
        send(parent, :checked_live_grant)
        :ok
      end)

    assert {:ok, :inserted} =
             EdgeRecord.ingest(live_bytes, live_headers, FakeLedgerRepo, live_opts)

    assert_received :checked_live_grant
    assert_received {:published, "metrics.timeseries.gauge.synth_late_metric"}
    assert_received {:published, "serviceradar.horizon.topology.snapshot"}
    assert FakeLedgerRepo.state().watermarks[watermark_key] == day5

    # 2. Older late PRIMARY record at day 3 skips grant check and topology snapshot, keeps metrics.
    old_late = telemetry_record(day3, 2, 202)
    {old_bytes, _sha, old_headers} = encode_late_primary_delivery(old_late, 2, key)

    late_opts =
      Keyword.put(base_opts, :check_grant_fn, fn _, _, _, _, _ ->
        raise "check_grant_fn must not run for late PRIMARY"
      end)

    assert {:ok, :inserted} = EdgeRecord.ingest(old_bytes, old_headers, FakeLedgerRepo, late_opts)
    assert_received {:published, "metrics.timeseries.gauge.synth_late_metric"}
    refute_received {:published, "serviceradar.horizon.topology.snapshot"}
    assert FakeLedgerRepo.state().watermarks[watermark_key] == day5

    # 3. Newer late PRIMARY record at day 6 skips grant check, applies topology snapshot, raises watermark.
    new_late = telemetry_record(day6, 3, 203)
    {new_bytes, _sha, new_headers} = encode_late_primary_delivery(new_late, 3, key)

    assert {:ok, :inserted} = EdgeRecord.ingest(new_bytes, new_headers, FakeLedgerRepo, late_opts)
    assert_received {:published, "metrics.timeseries.gauge.synth_late_metric"}
    assert_received {:published, "serviceradar.horizon.topology.snapshot"}
    assert FakeLedgerRepo.state().watermarks[watermark_key] == day6
  end
end
