defmodule ServiceRadar.TelemetryWriter.StateOwnersTest.FakeRepo do
  @moduledoc false

  def transaction(fun) do
    Process.put(:fake_repo_transactions, Process.get(:fake_repo_transactions, 0) + 1)
    {:ok, fun.()}
  catch
    {:fake_rollback, reason} -> {:error, reason}
  end

  def rollback(reason), do: throw({:fake_rollback, reason})

  def query(sql, params), do: Process.get(:fake_repo_query).(sql, params)

  def query!(sql, params) do
    {:ok, result} = query(sql, params)
    result
  end
end

defmodule ServiceRadar.TelemetryWriter.StateOwnersTest do
  use ExUnit.Case, async: false

  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.SlotLedger
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners
  alias ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows
  alias ServiceRadar.TelemetryWriter.StateOwnersTest.FakeRepo

  @scope "3f1c2b9a-6d4e-4a7b-8c1d-2e3f4a5b6c7d"
  @spool "0b9e8d7c-6b5a-4f3e-9d2c-1b0a9f8e7d6c"
  @digest String.duplicate("ab", 32)
  @semantic_digest String.duplicate("cd", 32)

  defmodule Projector do
    @moduledoc false
    def publish(_, attempt, _) do
      send(self(), {:published, attempt})
      :ok
    end

    def committed(_, attempt, _), do: send(self(), {:committed, attempt})
  end

  defmodule ActivationProjector do
    @moduledoc false
    def publish(_, result, _), do: result
  end

  defmodule InTxActivationProjector do
    @moduledoc false
    def project(_, _, result, _), do: result
  end

  describe "EdgeLedgerOwner" do
    test "refuses invalid sequence, event id, record digest and semantic digest; passes distinct digests" do
      parent = self()

      slot_fn = fn entries ->
        send(parent, {:entries, entries})
        {:ok, Map.new(entries, &{SlotLedger.ledger_key(&1), :inserted})}
      end

      inputs = [
        input(event: uuid(1), sequence: 0),
        input(event: "not-a-uuid"),
        input(event: uuid(2), digest: "abcd"),
        input(event: uuid(4), semantic_envelope_sha256: ""),
        input(event: uuid(5), semantic_envelope_sha256: "ef"),
        input(event: uuid(3))
      ]

      assert {:ok, result} =
               EdgeLedgerOwner.apply_batch(inputs,
                 repo: FakeRepo,
                 slot_ledger_batch_fn: slot_fn,
                 dlq_fn: fn _envelope -> :ok end
               )

      assert_received {:entries, [entry]}
      assert entry.event_id == uuid(3)
      assert entry.record_sha256 == :binary.copy(<<0xAB>>, 32)
      assert entry.semantic_envelope_sha256 == :binary.copy(<<0xCD>>, 32)
      assert result.committed == 1

      assert [
               {_, {:missing_required_field, :sequence}},
               {_, {:invalid_uuid, :event_id}},
               {_, {:invalid_digest, :digest}},
               {_, {:missing_required_field, :semantic_envelope_sha256}},
               {_, {:invalid_digest, :semantic_envelope_sha256}}
             ] = result.refused

      assert length(result.dlq_routed) == 5
    end

    test "a refusal rolls back the batch and re-commits only the accepted records" do
      parent = self()
      conflicted = uuid(10)

      slot_fn = fn entries ->
        send(parent, {:attempt, Enum.map(entries, & &1.event_id)})

        {:ok,
         Map.new(entries, fn e ->
           outcome = if e.event_id == conflicted, do: {:conflict, :digest}, else: :inserted
           {SlotLedger.ledger_key(e), outcome}
         end)}
      end

      Process.put(:fake_repo_transactions, 0)

      assert {:ok, result} =
               EdgeLedgerOwner.apply_batch(
                 [
                   input(event: uuid(11), contract: "serviceradar.mapper.devices.batch"),
                   input(event: conflicted)
                 ],
                 project_fn: fn _, _ ->
                   attempt = Process.get(:fake_repo_transactions)

                   ServiceRadar.Ash.NotificationQueue.after_commit(fn ->
                     send(self(), {:nested, attempt})
                   end)

                   EdgeLedgerOwner.DefaultAdapters.run_projector(
                     Projector,
                     FakeRepo,
                     %{network_scope_id: @scope, event_id: uuid(11)},
                     attempt,
                     %{primary?: true, gateway_id: "example"}
                   )
                 end,
                 repo: FakeRepo,
                 slot_ledger_batch_fn: slot_fn,
                 dlq_fn: fn _envelope -> :ok end
               )

      assert_received {:attempt, [_, ^conflicted]}
      assert_received {:nested, 2}
      refute_received {:nested, _}
      assert_received {:published, 2}
      refute_received {:published, _}
      assert_received {:attempt, [second]}
      assert_received {:committed, 2}
      refute_received {:committed, _}
      assert second == uuid(11)
      assert Process.get(:fake_repo_transactions) == 2
      assert result.committed == 1
      assert [{_, {:slot_or_ledger_conflict, :digest}}] = result.refused
    end

    test "deferred recovery commits with its peers and projects again on replay" do
      recovery = input(event: uuid(25), contract: "serviceradar.edge.recovery_control")

      opts = [
        repo: FakeRepo,
        project_fn: fn
          _, :inserted -> {:defer, :pending}
          _, :replay -> :ok
        end
      ]

      claim = fn outcome, entries ->
        {:ok, Map.new(entries, &{SlotLedger.ledger_key(&1), outcome})}
      end

      assert {:ok, %{committed: 2, retained: [{^recovery, :pending}], refused: []}} =
               EdgeLedgerOwner.apply_batch(
                 [recovery, input(event: uuid(26), sequence: 2)],
                 Keyword.put(opts, :slot_ledger_batch_fn, &claim.(:inserted, &1))
               )

      assert {:ok, %{replayed: 1, projected: 1, retained: []}} =
               EdgeLedgerOwner.apply(
                 recovery,
                 Keyword.put(opts, :slot_ledger_batch_fn, &claim.(:replay, &1))
               )
    end

    test "default projector refuses undecodable state-bearing records and retains DLQ failures" do
      inserted = fn entries ->
        {:ok, Map.new(entries, &{SlotLedger.ledger_key(&1), :inserted})}
      end

      state = input(event: uuid(20), contract: "serviceradar.sweep.observation")

      assert {:ok, %{refused: [{_, {:missing_record_bytes, "serviceradar.sweep.observation"}}]}} =
               EdgeLedgerOwner.apply_batch([state],
                 repo: FakeRepo,
                 slot_ledger_batch_fn: inserted,
                 dlq_fn: fn _ -> :ok end
               )

      refusing = [
        repo: FakeRepo,
        slot_ledger_batch_fn: inserted,
        project_fn: fn _, _ -> {:refused, :bad} end,
        dlq_fn: fn _ -> {:error, :nats_unavailable} end
      ]

      assert {:error, {:edge_record_retained, {:dlq_failed, :bad}}} =
               EdgeLedgerOwner.apply(state, refusing)

      recovery = input(event: uuid(21), contract: "serviceradar.edge.recovery_control")

      assert {:error, {:edge_record_retained, {:recovery_retained, :bad}}} =
               EdgeLedgerOwner.apply(recovery, Keyword.put(refusing, :dlq_fn, fn _ -> :ok end))
    end

    test "DLQs permanent source_snapshot_activation_failed errors while retaining bare sync_run_incomplete" do
      inserted = fn entries ->
        {:ok, Map.new(entries, &{SlotLedger.ledger_key(&1), :inserted})}
      end

      permanent = {:error, {:source_snapshot_activation_failed, :sync_run_incomplete}}
      resumable = {:error, :sync_run_incomplete}
      record = input(event: uuid(22), contract: "serviceradar.sync.page.batch")
      parent = self()

      dlq_fn = fn envelope ->
        send(parent, {:dlq, envelope})
        :ok
      end

      # after_commit path: permanent activation failure is refused, DLQ'd, and not retained.
      assert {:ok,
              %{
                retained: [],
                refused: [{^record, {:source_snapshot_activation_failed, :sync_run_incomplete}}],
                dlq_routed: [
                  %{reason: {:source_snapshot_activation_failed, :sync_run_incomplete}}
                ]
              }} =
               EdgeLedgerOwner.apply_batch([record],
                 repo: FakeRepo,
                 slot_ledger_batch_fn: inserted,
                 dlq_fn: dlq_fn,
                 project_fn: fn _, _ ->
                   EdgeLedgerOwner.DefaultAdapters.run_projector(
                     ActivationProjector,
                     FakeRepo,
                     %{network_scope_id: @scope, event_id: uuid(22)},
                     permanent,
                     %{primary?: true, gateway_id: "example"}
                   )
                 end
               )

      assert_received {:dlq,
                       %{reason: {:source_snapshot_activation_failed, :sync_run_incomplete}}}

      # after_commit path: resumable bare :sync_run_incomplete stays retained and is NOT DLQ'd.
      assert {:ok, %{retained: [{^record, :sync_run_incomplete}], refused: [], dlq_routed: []}} =
               EdgeLedgerOwner.apply_batch([record],
                 repo: FakeRepo,
                 slot_ledger_batch_fn: inserted,
                 dlq_fn: dlq_fn,
                 project_fn: fn _, _ ->
                   EdgeLedgerOwner.DefaultAdapters.run_projector(
                     ActivationProjector,
                     FakeRepo,
                     %{network_scope_id: @scope, event_id: uuid(22)},
                     resumable,
                     %{primary?: true, gateway_id: "example"}
                   )
                 end
               )

      refute_received {:dlq, _}

      # in-tx path: consistent classification in run_projector/5.
      assert {:refused, {:source_snapshot_activation_failed, :sync_run_incomplete}} =
               EdgeLedgerOwner.DefaultAdapters.run_projector(
                 InTxActivationProjector,
                 FakeRepo,
                 %{network_scope_id: @scope, event_id: uuid(22)},
                 permanent,
                 %{primary?: true, gateway_id: "example"}
               )

      assert {:error, :sync_run_incomplete} =
               EdgeLedgerOwner.DefaultAdapters.run_projector(
                 InTxActivationProjector,
                 FakeRepo,
                 %{network_scope_id: @scope, event_id: uuid(22)},
                 resumable,
                 %{primary?: true, gateway_id: "example"}
               )
    end

    test "SlotLedger persists distinct record_sha256 and semantic_envelope_sha256 digests" do
      replayed = uuid(31)
      conflicted = uuid(32)
      parent = self()
      rec = :binary.copy(<<0x11>>, 32)
      sem = :binary.copy(<<0x22>>, 32)

      Process.put(:fake_repo_query, fn sql, params ->
        send(parent, {:sql, sql, params})

        rows =
          if sql =~ "edge_delivery_slots" do
            for id <- [uuid(30), replayed, conflicted],
                do: [dump(@scope), "agent-1", dump(@spool), seq(id)]
          else
            [[dump(@scope), dump(uuid(30)), true], [dump(@scope), dump(replayed), false]]
          end

        {:ok, %{rows: rows}}
      end)

      entries =
        for id <- [uuid(30), replayed, conflicted] do
          %{
            scope: @scope,
            agent_id: "agent-1",
            spool_id: @spool,
            sequence: seq(id),
            event_id: id,
            record_sha256: rec,
            semantic_envelope_sha256: sem
          }
        end

      assert {:ok, outcomes} = SlotLedger.claim(FakeRepo, entries)
      assert_received {:sql, slot_sql, [_s, _a, _sp, _seq, _e, slot_recs, slot_sems]}
      assert slot_sql =~ "SELECT s, a, sp, seq, r, e, sem"
      assert slot_recs == [rec, rec, rec]
      assert slot_sems == [sem, sem, sem]

      assert_received {:sql, ledger_sql, [_s, _e, ledger_sems, ledger_recs]}
      assert ledger_sql =~ "SELECT s, e, sem, r, 'live'"
      assert ledger_sems == [sem, sem, sem]
      assert ledger_recs == [rec, rec, rec]

      assert outcomes[{@scope, uuid(30)}] == :inserted
      assert outcomes[{@scope, replayed}] == :replay
      assert {:conflict, {:event_id_conflict, ^conflicted}} = outcomes[{@scope, conflicted}]
    end

    test "DefaultAdapters.dlq_subject/1 and publish_dlq/2 unwrap ResolvedRoute for primary, audit, and fallback sources" do
      parent = self()

      request = fn subject, body, opts ->
        send(parent, {:published_dlq, subject, body, Keyword.get(opts, :headers, [])})
        {:ok, %{body: ~s({"stream":"TELEMETRY_EDGE_RECORD_DLQ_V1_BULK","seq":1})}}
      end

      cases = [
        {"telemetry.edge-record.v1.bulk.p03",
         "telemetry.edge-record-dlq.v1.bulk.p03.serviceradar_sync_page_batch.v1",
         "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK"},
        {"telemetry.edge-record-audit.v1.bulk.p03",
         "telemetry.edge-record-dlq.v1.bulk.p03.serviceradar_sync_page_batch.v1",
         "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK"},
        {"telemetry.edge-record.v1.interactive.p01",
         "telemetry.edge-record-dlq.v1.interactive.p01.serviceradar_sync_page_batch.v1",
         "TELEMETRY_EDGE_RECORD_DLQ_V1_INTERACTIVE"},
        {"telemetry.unknown.v1.bulk.p07",
         "telemetry.edge-record-dlq.v1.bulk.p00.serviceradar.sync.page.batch.v1",
         "TELEMETRY_EDGE_RECORD_DLQ_V1_BULK"}
      ]

      for {source_subject, expected_subject, expected_stream} <- cases do
        envelope = %{
          contract: "serviceradar.sync.page.batch",
          payload: <<1, 2, 3>>,
          headers: [
            {"Sr-Edge-Dlq-Source-Subject", source_subject},
            {"Sr-Edge-Dlq-Source-Stream", "TELEMETRY_EDGE_RECORD_V1_BULK"},
            {"Sr-Edge-Dlq-Source-Sequence", "21721"}
          ]
        }

        assert EdgeLedgerOwner.DefaultAdapters.dlq_subject(envelope) == expected_subject
        assert :ok = EdgeLedgerOwner.DefaultAdapters.publish_dlq(envelope, request: request)

        assert_received {:published_dlq, ^expected_subject, <<1, 2, 3>>, headers}
        assert {"Nats-Expected-Stream", expected_stream} in headers
        assert {"Nats-Msg-Id", "edge-dlq:TELEMETRY_EDGE_RECORD_V1_BULK:21721"} in headers
      end
    end

    test "DefaultAdapters.project/3 handles 2-tuple decoded TelemetryBatch" do
      batch = %TelemetryBatch{
        source: %Serviceradar.Agent.Addon.V1.TelemetrySource{
          source_type: "netprobe",
          source_instance: "10.0.2.8",
          metadata: %{
            "serviceradar.producer_type" => "addon",
            "serviceradar.producer_id" => "netprobe"
          }
        },
        records: [
          %TelemetryRecord{
            event_id: "disc-1",
            payload_kind: :TELEMETRY_PAYLOAD_KIND_DISCOVERY_V1,
            payload: <<1, 2, 3>>
          },
          %TelemetryRecord{
            event_id: "ocsf-1",
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
            payload: <<4, 5, 6>>
          }
        ]
      }

      record = %EdgeRecordV1{
        event_id: Ecto.UUID.dump!(uuid(41)),
        network_scope_id: Ecto.UUID.dump!(@scope),
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        projected_row_count: 2,
        payload: TelemetryBatch.encode(batch),
        output_contract: %Serviceradar.Edge.V1.EdgeOutputContractRef{
          contract_id: "serviceradar.telemetry.batch",
          contract_version: 1
        },
        producer_context: %Serviceradar.Edge.V1.EdgeProducerContext{
          origin_principal_id: "agent-1",
          producer_assignment_id: Ecto.UUID.dump!(uuid(42)),
          authority_epoch: 1
        }
      }

      entry = %{
        contract: "serviceradar.telemetry.batch",
        agent_id: "agent-1",
        headers: [],
        decoded_payload: EdgeRecordV1.encode(record)
      }

      assert {:after_commit, callback} =
               EdgeLedgerOwner.DefaultAdapters.project(entry, :inserted, FakeRepo)

      assert is_function(callback, 0)
    end
  end

  test "only live correlated devices reach promotion and Trivy alerts" do
    if !Process.whereis(DeviceCorrelationCache), do: start_supervised!(DeviceCorrelationCache)

    Process.put(:fake_repo_query, fn sql, params ->
      rows = if sql =~ "ocsf_devices" and params == ["sr:live"], do: [params], else: []
      {:ok, %{rows: rows}}
    end)

    for {hint, cached, expected} <- [
          {"host.example.com", "sr:live", "sr:live"},
          {"sr:stale", "sr:stale", nil}
        ] do
      DeviceCorrelationCache.put(DeviceCorrelationCache.cache_key(%{device_uid: hint}), cached)

      creator = fn _, opts ->
        assert opts[:device_uid] == expected
        {:ok, :skipped}
      end

      promo = %{
        promotion_rule_id: "rule-1",
        event_id: uuid(33),
        event_timestamp_ns: 1_700_000_000_000_000_000,
        device_uid: hint
      }

      assert {:ok, :skipped, _} =
               PromotionAlertOwner.apply(promo, repo: FakeRepo, alert_creator: creator)

      payload = %{
        report_key: uuid(51),
        observation_id: uuid(52),
        severity_id: 5,
        finding_count: 2,
        observed_at_ns: promo.event_timestamp_ns,
        device_uid: hint
      }

      assert {:ok, %{transition: :new}} =
               TrivyOwner.apply(payload,
                 repo: FakeRepo,
                 create_alert_fn: creator,
                 upsert_report_fn: fn _, _ -> {:ok, %{previous_promoted_digest: nil}} end,
                 publish_transition_fn: fn _, _ -> :ok end,
                 advance_digest_fn: fn _, _ -> :ok end
               )
    end
  end

  describe "PromotionAlertOwner" do
    test "derives deterministic RFC 9562 UUIDv7 fire keys matching Rust byte-for-byte" do
      ts_ms = 1_765_500_000_123

      assert PromotionAlertOwner.fire_key("promo-rule-1", "event-1", ts_ms) ==
               "019b1000-177b-7574-b64c-489b9a9fc950"

      embedded = "019b1000-18c8-7abc-8123-456789abcdef"
      assert {:ok, 1_765_500_000_456} == PromotionAlertOwner.uuid_v7_timestamp_ms(embedded)
      assert :error == PromotionAlertOwner.uuid_v7_timestamp_ms(uuid(1))

      assert PromotionAlertOwner.fire_key("promo-rule-1", embedded, ts_ms) ==
               PromotionAlertOwner.fire_key("promo-rule-1", embedded, 0)
    end

    test "only explicit rule severity overrides the numeric OCSF event severity" do
      Process.put(:fake_repo_query, fn _, _ -> {:ok, %{rows: []}} end)

      for {id, label, override} <- [
            {0, "Unknown", nil},
            {6, "Fatal", nil},
            {1, "Informational", nil},
            {2, "Low", nil},
            {6, "Fatal", "info"}
          ] do
        config = if override, do: %{"severity" => override}, else: %{}

        payload = %{
          promotion_rule_id: "rule-1",
          event_id: "evt-1",
          event_timestamp_ns: 1_765_500_000_123_000_000,
          severity_id: id,
          severity: label,
          alert_config_json: Jason.encode!(config)
        }

        creator = fn event, opts ->
          assert event.severity_id == id
          assert event.severity == label
          assert Map.take(opts[:alert], ["severity"]) == config
          refute Map.has_key?(opts[:alert]["metadata"], "event_summary")
          {:ok, :skipped}
        end

        assert {:ok, :skipped, _} =
                 PromotionAlertOwner.apply(payload, repo: FakeRepo, alert_creator: creator)
      end
    end

    test "creates one alert, stamps its fire key, and treats a redelivery as a duplicate" do
      parent = self()
      alert_id = uuid(40)
      event_ts_ms = 1_765_500_000_123
      fire_key = PromotionAlertOwner.fire_key("rule-1", "evt-1", event_ts_ms)
      assert String.at(fire_key, 14) == "7"
      assert String.at(fire_key, 19) in ["8", "9", "a", "b"]
      store = start_supervised!({Agent, fn -> nil end})

      Process.put(:fake_repo_query, fn sql, params ->
        cond do
          sql =~ "pg_advisory_xact_lock" ->
            {:ok, %{rows: [[nil]], num_rows: 1}}

          sql =~ "SELECT id FROM platform.alerts" ->
            assert params == [dump(fire_key)]
            rows = if id = Agent.get(store, & &1), do: [[dump(id)]], else: []
            {:ok, %{rows: rows, num_rows: length(rows)}}

          sql =~ "UPDATE platform.alerts SET fire_key" ->
            assert params == [dump(fire_key), dump(alert_id)]
            Agent.update(store, fn _ -> alert_id end)
            {:ok, %{rows: [], num_rows: 1}}
        end
      end)

      creator = fn event, opts ->
        assert event.severity_id == 0
        send(parent, {:created, event.id, opts[:return_notifications?]})
        {:ok, %{id: alert_id}, []}
      end

      payload = %{
        promotion_rule_id: "rule-1",
        event_id: "evt-1",
        event_timestamp_ns: event_ts_ms * 1_000_000,
        title: "",
        severity_id: 0
      }

      opts = [repo: FakeRepo, alert_creator: creator]

      assert {:ok, :created, %{fire_key: ^fire_key}} = PromotionAlertOwner.apply(payload, opts)
      assert_received {:created, "evt-1", true}

      assert {:ok, :duplicate, %{alert: %{id: ^alert_id}}} =
               PromotionAlertOwner.apply(payload, opts)

      refute_received {:created, _, _}

      failing = [repo: FakeRepo, alert_creator: fn _e, _o -> {:error, :fk} end]
      Agent.update(store, fn _ -> nil end)

      assert {:error, {:alert_creation_failed, :fk}} = PromotionAlertOwner.apply(payload, failing)

      assert {:error, {:fire_key_mismatch, _}} =
               PromotionAlertOwner.apply(Map.put(payload, :fire_key, uuid(41)), opts)
    end
  end

  describe "TrivyOwner" do
    test "matches worked RFC 9562 UUIDv7 vectors for transition IDs and report-to-log links" do
      payload = %{
        report_key: uuid(50),
        observation_id: uuid(50),
        report_kind: "VulnerabilityReport",
        severity_id: 5,
        finding_count: 3,
        observed_at_ns: 1_700_000_000_000_000_000
      }

      event = TrivyOwner.build_transition_event(payload, uuid(50), :changed, "s4:n1", "s5:n3")
      resolved = TrivyOwner.build_transition_event(payload, uuid(50), :resolved, "s5:n3", nil)

      assert {event.class_uid, event.category_uid, event.activity_id, event.type_uid,
              event.severity_id} ==
               {2002, 2, 2, 200_202, 5}

      assert event.metadata["service_radar"]["transition"] == "changed"
      assert event.id == "018bcfe5-6800-72b5-b47c-a3a10c2909ca"
      assert resolved.activity_id == 3 and resolved.message =~ "Resolved below High"
      assert resolved.id == "018bcfe5-6800-7a37-b74b-f1293424f67d"

      assert event.metadata["service_radar"]["source_log_id"] ==
               "018bcfe5-6800-7a98-b041-490c7af3f8d1"

      assert ReportRows.log_uuid(uuid(50), event.time) == "018bcfe5-6800-7a98-b041-490c7af3f8d1"

      assert TrivyOwner.transition_event_id(uuid(50), "s5:n3", "2023-11-14T22:13:20.001000Z") ==
               "018bcfe5-6801-7f4a-ac3f-85fb36acbe0d"

      refute TrivyOwner.transition_event_id(uuid(51), "s5:n3", DateTime.to_iso8601(event.time)) ==
               event.id

      assert String.at(event.id, 14) == "7" and String.at(event.id, 19) in ["8", "9", "a", "b"]
    end

    test "advances the digest only after publish and the Critical alert succeed" do
      parent = self()

      payload = %{
        report_key: uuid(51),
        observation_id: uuid(52),
        severity_id: 5,
        finding_count: 2,
        observed_at_ns: 1_700_000_000_000_000_000
      }

      Process.put(:fake_repo_query, fn sql, params ->
        cond do
          sql =~ "UPDATE platform.alerts" ->
            Process.put({:alert_id, hd(params)}, List.last(params))
            {:ok, %{num_rows: 1}}

          sql =~ "SELECT id" and Process.get({:alert_id, hd(params)}) != nil ->
            {:ok, %{rows: [[Process.get({:alert_id, hd(params)})]]}}

          true ->
            {:ok, %{rows: []}}
        end
      end)

      opts = fn publish ->
        [
          repo: FakeRepo,
          upsert_report_fn: fn _p, _d -> {:ok, %{previous_promoted_digest: nil}} end,
          publish_transition_fn: publish,
          create_alert_fn: fn _e, _o -> send(parent, :alerted) && {:ok, %{id: uuid(55)}, []} end,
          advance_digest_fn: fn _k, d -> send(parent, {:advanced, d}) && :ok end
        ]
      end

      assert {:error, {:transition_publish_failed, :nats}} =
               TrivyOwner.apply(payload, opts.(fn _s, _e -> {:error, :nats} end))

      refute_received {:advanced, _}

      failure =
        Keyword.put(opts.(fn _, _ -> :ok end), :advance_digest_fn, fn _, _ ->
          {:error, :digest}
        end)

      assert {:error, :digest} = TrivyOwner.apply(payload, failure)
      assert_received :alerted

      assert {:ok, %{transition: :new, digest_advanced?: true, alert_created?: false}} =
               TrivyOwner.apply(payload, opts.(fn _s, _e -> {:ok, :puback} end))

      refute_received :alerted
      assert_received {:advanced, "s5:n2"}

      resolved = %{
        payload
        | observation_id: uuid(53),
          severity_id: 1,
          finding_count: 0,
          observed_at_ns: 1_700_000_100_000_000_000
      }

      lookup = fn input, _ ->
        assert input.report_key == payload.report_key
        {:ok, %{previous_promoted_digest: "s5:n2"}}
      end

      publish = fn _, event ->
        assert event.activity_id == 3

        assert event.metadata["service_radar"]["source_log_id"] ==
                 ReportRows.log_uuid(uuid(53), event.time)

        :ok
      end

      assert {:ok, %{transition: :resolved, alert_created?: false}} =
               TrivyOwner.apply(resolved, Keyword.put(opts.(publish), :upsert_report_fn, lookup))

      assert_received {:advanced, nil}
    end
  end

  describe "fenced SNMP fact and host interface persistence" do
    test "writes matching identity with trimmed partition and rejects stale, tombstoned, or rebound devices" do
      handler = "state-owners-fence-#{inspect(make_ref())}"
      parent = self()

      events = [
        [:serviceradar, :identity_fence, :stale],
        [:serviceradar, :identity_fence, :retained],
        [:serviceradar, :identity_fence, :abandoned]
      ]

      :telemetry.attach_many(
        handler,
        events,
        fn ev, _m, meta, _ -> send(parent, {ev, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      state =
        start_supervised!(
          {Agent,
           fn ->
             %{
               pins: %{"sr:a" => 1, "sr:b" => 1},
               stale: MapSet.new(),
               tombstones: [],
               ips: %{{"alpha", "192.0.2.10"} => "sr:a", {"default", "192.0.2.10"} => "sr:b"},
               agents: %{"agent-1" => "sr:a"}
             }
           end}
        )

      defmodule StubFence do
        @moduledoc false
        def pin_batch(uids) do
          pins = Agent.get(Process.get(:fence_state), & &1.pins)
          if pins == :raise, do: raise("pin unavailable")
          Map.new(uids, &{&1, Map.get(pins, &1, :absent)})
        end

        def take_retained(pins, pipeline) do
          {ret, rest} = Map.split_with(pins, fn {_u, p} -> p == :retained end)

          Enum.each(
            Map.keys(ret),
            &send(
              Process.get(:fence_parent),
              {[:serviceradar, :identity_fence, :retained],
               %{pipeline: pipeline, device_id: &1, reason: :retained}}
            )
          )

          {rest, MapSet.new(Map.keys(ret))}
        end

        def fenced_write(pins, pipeline, fun) do
          merged_or_retained =
            for {uid, pin} <- pins, pin in [:merged, :retained], into: MapSet.new(), do: uid

          stale =
            :fence_state
            |> Process.get()
            |> Agent.get(& &1.stale)
            |> MapSet.intersection(MapSet.new(Map.keys(pins)))
            |> MapSet.union(merged_or_retained)

          Enum.each(
            stale,
            &send(
              Process.get(:fence_parent),
              {[:serviceradar, :identity_fence, :stale], %{pipeline: pipeline, device_id: &1}}
            )
          )

          case fun.(stale) do
            {:ok, value} -> {:ok, {value, stale}}
            {:error, _} = err -> err
          end
        end

        def abandon(pins, pipeline) do
          Enum.each(
            Map.keys(pins),
            &send(
              Process.get(:fence_parent),
              {[:serviceradar, :identity_fence, :abandoned], %{pipeline: pipeline, device_id: &1}}
            )
          )

          :ok
        end
      end

      Process.put(:fence_state, state)
      Process.put(:fence_parent, parent)

      Process.put(:fake_repo_query, fn sql, [ids] ->
        rows =
          if sql =~ "deleted_reason <> 'merged'" do
            t = Agent.get(state, & &1.tombstones)
            for id <- ids, id in t, do: [id]
          else
            []
          end

        {:ok, %{rows: rows}}
      end)

      opts = [
        repo: FakeRepo,
        fence_mod: StubFence,
        device_lookup_fn: fn ips, part ->
          assert part == String.trim(part)
          map = Agent.get(state, & &1.ips)
          Map.new(ips, fn ip -> {ip, %{canonical_device_id: Map.get(map, {part, ip})}} end)
        end,
        follow_canonical_fn: fn
          "sr:old" -> "sr:survivor"
          uid -> uid
        end,
        agent_lookup_fn: fn _ids -> Agent.get(state, & &1.agents) end,
        locked_agent_lookup_fn: fn _ids -> Agent.get(state, & &1.agents) end,
        write_snmp_fn: fn rows ->
          send(parent, {:snmp_written, rows})
          :ok
        end,
        write_host_fn: fn row ->
          send(parent, {:host_written, row})
          {:ok, 1}
        end
      ]

      snmp = fn uid, part, ip ->
        fact = %{"oid" => "1.3.6.1.2.1.1.5.0", "oid_name" => "sysName", "value" => "rtr"}
        fact = if ip, do: Map.put(fact, "target_device_ip", ip), else: fact

        %{
          device_uid: uid,
          partition: part,
          observed_at_ns: 1_750_000_000_000_000_000,
          facts_json: Jason.encode!(fact)
        }
      end

      host = fn uid, part, agent ->
        %{
          device_uid: uid,
          partition: part,
          if_index: 7,
          host_ip: "192.0.2.10",
          observed_at_ns: 1_750_000_000_000_000_000,
          attributes_json:
            Jason.encode!(%{
              "if_name" => "eth0",
              "interface_kind" => "physical",
              "oper_state" => "up",
              "agent_id" => agent
            })
        }
      end

      # 1. Healthy match with padded partition trims cleanly and emits no fence events.
      assert {:ok, %{result: 1}} =
               InventoryAndTelemetryOwners.device_snmp_fact(
                 snmp.("sr:a", "  alpha  ", "192.0.2.10"),
                 opts
               )

      assert_received {:snmp_written,
                       [
                         %{
                           device_id: "sr:a",
                           metric_type: "snmp",
                           metadata: %{"oid" => "1.3.6.1.2.1.1.5.0"}
                         }
                       ]}

      assert {:ok, %{result: 1}} =
               InventoryAndTelemetryOwners.interface_host_observation(
                 host.("sr:a", "   ", "agent-1"),
                 opts
               )

      assert_received {:host_written, %{device_id: "sr:a", partition: "default"}}
      refute_received {[:serviceradar, :identity_fence, _], _}

      # 2. Blank partition trims to "default" and isolates from "alpha"; IP move redirects A -> B.
      Agent.update(state, &%{&1 | ips: %{{"default", "192.0.2.10"} => "sr:b"}})

      assert {:ok, %{result: 1}} =
               InventoryAndTelemetryOwners.device_snmp_fact(
                 snmp.("sr:a", "   ", "192.0.2.10"),
                 opts
               )

      assert_received {:snmp_written, [%{device_id: "sr:b"}]}

      assert_received {[:serviceradar, :identity_fence, :stale],
                       %{device_id: "sr:a", reason: :binding_changed}}

      # 3. Merged explicit SNMP fact follows canonical survivor.
      Agent.update(state, &%{&1 | pins: %{"sr:old" => :merged, "sr:survivor" => 2}})

      assert {:ok, %{result: 1}} =
               InventoryAndTelemetryOwners.device_snmp_fact(snmp.("sr:old", "default", nil), opts)

      assert_received {:snmp_written, [%{device_id: "sr:survivor"}]}
      assert_received {[:serviceradar, :identity_fence, :stale], %{device_id: "sr:old"}}

      # 4. Non-merge tombstone with no replacement is withheld.
      Agent.update(state, &%{&1 | pins: %{"sr:dead" => 3}, tombstones: ["sr:dead"]})

      assert {:ok, %{result: 0}} =
               InventoryAndTelemetryOwners.device_snmp_fact(
                 snmp.("sr:dead", "default", nil),
                 opts
               )

      refute_received {:snmp_written, _}

      assert_received {[:serviceradar, :identity_fence, :retained],
                       %{device_id: "sr:dead", reason: :tombstoned}}

      # 5. Rebound agent link redirects host interface observation to the live target.
      Agent.update(
        state,
        &%{&1 | pins: %{"sr:a" => 1, "sr:b" => 1}, tombstones: [], agents: %{"agent-1" => "sr:b"}}
      )

      assert {:ok, %{result: 1}} =
               InventoryAndTelemetryOwners.interface_host_observation(
                 host.("sr:a", "default", "agent-1"),
                 opts
               )

      assert_received {:host_written, %{device_id: "sr:b"}}

      assert_received {[:serviceradar, :identity_fence, :stale],
                       %{device_id: "sr:a", reason: :binding_changed}}

      # 6. Second stale transition abandons the write; pin failure fails closed.
      Agent.update(
        state,
        &%{&1 | pins: %{"sr:a" => 1}, stale: MapSet.new(["sr:a"]), agents: %{"agent-1" => "sr:a"}}
      )

      assert {:ok, %{result: 0}} =
               InventoryAndTelemetryOwners.interface_host_observation(
                 host.("sr:a", "default", "agent-1"),
                 opts
               )

      refute_received {:host_written, _}
      assert_received {[:serviceradar, :identity_fence, :abandoned], %{device_id: "sr:a"}}

      Agent.update(state, &%{&1 | pins: :raise})

      assert {:ok, %{result: 0}} =
               InventoryAndTelemetryOwners.device_snmp_fact(snmp.("sr:a", "default", nil), opts)

      refute_received {:snmp_written, _}
    end
  end

  defp input(attrs) do
    event = Keyword.fetch!(attrs, :event)

    %{
      scope: @scope,
      agent_id: "agent-1",
      spool_id: @spool,
      sequence: Keyword.get(attrs, :sequence, seq(event)),
      event_id: event,
      digest: Keyword.get(attrs, :digest, @digest),
      semantic_envelope_sha256: Keyword.get(attrs, :semantic_envelope_sha256, @semantic_digest),
      contract: Keyword.get(attrs, :contract, "serviceradar.metrics.batch"),
      headers: [{"Nats-Msg-Id", event}]
    }
  end

  defp mailbox,
    do:
      (receive do
         msg -> [msg | mailbox()]
       after
         0 -> []
       end)

  defp uuid(n),
    do: "00000000-0000-4000-8000-" <> String.pad_leading(Integer.to_string(n), 12, "0")

  defp dump(uuid), do: Ecto.UUID.dump!(uuid)

  defp seq(uuid),
    do:
      (case uuid |> String.slice(-4, 4) |> Integer.parse() do
         {n, ""} -> n + 1
         _ -> 1
       end)
end
