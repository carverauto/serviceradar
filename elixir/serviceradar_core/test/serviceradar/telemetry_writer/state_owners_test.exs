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
  use ExUnit.Case, async: true

  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner.SlotLedger
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners, as: Owners
  alias ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.Router
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner.ReportRows
  alias ServiceRadar.TelemetryWriter.StateOwnersTest.FakeRepo

  @scope "3f1c2b9a-6d4e-4a7b-8c1d-2e3f4a5b6c7d"
  @spool "0b9e8d7c-6b5a-4f3e-9d2c-1b0a9f8e7d6c"
  @digest String.duplicate("ab", 32)
  @semantic_digest String.duplicate("cd", 32)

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
                 [input(event: conflicted), input(event: uuid(11))],
                 repo: FakeRepo,
                 slot_ledger_batch_fn: slot_fn,
                 dlq_fn: fn _envelope -> :ok end
               )

      assert_received {:attempt, [^conflicted, _]}
      assert_received {:attempt, [second]}
      assert second == uuid(11)
      assert Process.get(:fake_repo_transactions) == 2
      assert result.committed == 1
      assert [{_, {:slot_or_ledger_conflict, :digest}}] = result.refused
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
      assert ReportRows.log_uuid(uuid(50), event.time) == "018bcfe5-6800-7a98-b041-490c7af3f8d1"

      assert TrivyOwner.transition_event_id(uuid(50), "s5:n3", "2023-11-14T22:13:20.001000Z") ==
               "018bcfe5-6801-7f4a-ac3f-85fb36acbe0d"

      refute TrivyOwner.transition_event_id(uuid(51), "s5:n3", DateTime.to_iso8601(event.time)) ==
               event.id

      assert String.at(event.id, 14) == "7" and String.at(event.id, 19) in ["8", "9", "a", "b"]
    end

    test "advances the digest only after publish and the Critical alert succeed" do
      parent = self()
      payload = %{report_key: uuid(51), severity_id: 5, finding_count: 2}

      opts = fn publish ->
        [
          upsert_report_fn: fn _p, _d -> {:ok, %{previous_promoted_digest: nil}} end,
          publish_transition_fn: publish,
          create_alert_fn: fn _e, _o -> send(parent, :alerted) && {:ok, %{}} end,
          advance_digest_fn: fn _k, d -> send(parent, {:advanced, d}) && :ok end
        ]
      end

      assert {:error, {:transition_publish_failed, :nats}} =
               TrivyOwner.apply(payload, opts.(fn _s, _e -> {:error, :nats} end))

      refute_received {:advanced, _}

      assert {:ok, %{transition: :new, digest_advanced?: true}} =
               TrivyOwner.apply(payload, opts.(fn _s, _e -> {:ok, :puback} end))

      assert_received :alerted
      assert_received {:advanced, "s5:n2"}
    end
  end

  describe "AnalyticsOwner" do
    test "commits transition before publishing, withholds rate commit on publish failure, and never rate-limits clears" do
      parent = self()

      tx = fn fun ->
        r = fun.()
        send(parent, :tx_committed)
        {:ok, r}
      end

      decision = fn _p, _c -> {:ok, %{episode_uid: "ep", emit_transition?: true}} end

      base = [
        tx_fn: tx,
        upsert_episode_fn: decision,
        insert_transition_fn: fn rec, _d ->
          send(parent, {:inserted, rec.transition})
          {:ok, :inserted}
        end,
        publish_transition_fn: fn subj, ev ->
          send(parent, {:published, subj, ev.id})
          :ok
        end,
        rate_count_fn: fn _ -> 99 end,
        commit_rate_guard_fn: fn r ->
          send(parent, {:rate_committed, r})
          :ok
        end,
        rate_limit_per_hour: 1
      ]

      for kind <- ["anomaly_clear", "anomaly_drift_clear", "cleared"] do
        assert {:ok,
                %{
                  transition: "clear",
                  emitted?: true,
                  transition_inserted?: true,
                  published?: true
                }} =
                 AnalyticsOwner.apply_prediction(%{series_key: "s", transition_kind: kind}, base)

        assert_received {:inserted, "clear"}
        assert_received :tx_committed
        assert_received {:published, "events.analytics.prediction.transition", _}
      end

      assert {:ok, %{transition: "open", emitted?: false, published?: false}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "anomaly_open"},
                 base
               )

      fail_pub =
        base
        |> Keyword.put(:rate_count_fn, fn _ -> 0 end)
        |> Keyword.put(:publish_transition_fn, fn _s, _e -> {:error, :nats_down} end)

      assert {:error, {:prediction_publish_failed, :nats_down}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 fail_pub
               )

      refute_received {:rate_committed, _}

      replay =
        base
        |> Keyword.put(:rate_count_fn, fn _ -> 0 end)
        |> Keyword.put(:upsert_episode_fn, fn _p, _c ->
          {:ok, %{episode_uid: "ep", emit_transition?: true, replayed?: true}}
        end)

      assert {:ok, %{replayed?: true, published?: true, rate_guard_committed?: false}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 replay
               )

      refute_received {:rate_committed, _}

      failing = Keyword.put(base, :upsert_episode_fn, fn _p, _c -> {:error, :db} end)

      assert {:error, {:analytics_prediction_failed, {:prediction_upsert_failed, :db}}} =
               AnalyticsOwner.apply_prediction(
                 %{series_key: "s", transition_kind: "open"},
                 failing
               )
    end

    test "enforces max committed fence, propagates lookup errors, and publishes after lock commit" do
      parent = self()

      lock = fn key, fun ->
        send(parent, {:lock, key})
        result = fun.()
        send(parent, :committed)
        result
      end

      inv = %{entity_key: "sr:dev-1", finding_id: "CVE-2026-0001", version_fence: 2}

      assert {:ok,
              %{status: :stale_fence, incoming_fence: 2, current_fence: 3, published?: false}} =
               AnalyticsOwner.apply_inventory(inv,
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:ok, 3} end,
                 upsert_finding_fn: fn _ -> flunk("stale fence must not upsert") end,
                 publish_event_fn: fn _, _ -> flunk("stale fence must not publish") end
               )

      assert {:error, {:fence_lookup_failed, :db_down}} =
               AnalyticsOwner.apply_inventory(inv,
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:error, :db_down} end,
                 upsert_finding_fn: fn _ -> flunk("lookup failure must not upsert") end,
                 publish_event_fn: fn _, _ -> flunk("lookup failure must not publish") end
               )

      flush_mailbox()

      assert {:ok, %{status: :applied, published?: true}} =
               AnalyticsOwner.apply_inventory(%{inv | version_fence: 3},
                 acquire_lock_fn: lock,
                 current_fence_fn: fn _ -> {:ok, 3} end,
                 upsert_finding_fn: fn p -> {:ok, p} end,
                 publish_event_fn: fn _s, _e -> send(parent, :published) && :ok end
               )

      assert mailbox() == [
               {:lock, "serviceradar:inventory-vulnerability-lifecycle:CVE-2026-0001"},
               :committed,
               :published
             ]
    end
  end

  describe "InventoryAndTelemetryOwners" do
    test "exposure delivery checks ownership through the probe with_lane hands its callback" do
      parent = self()
      probe = fn -> send(parent, :probed) && :ok end
      acquire = fn {74_525, 3}, fun -> fun.(probe) end
      payload = %{bucket_id: 3, batch_id: "batch-1"}

      assert {:ok, %{status: :completed}} =
               Owners.exposure_delivery(payload,
                 acquire_session_lock_fn: acquire,
                 journal_fn: fn _t, _e -> :ok end,
                 persist_chunk_fn: fn _p -> :ok end
               )

      assert_received :probed
      assert_received :probed

      assert {:error, {:invalid_exposure_payload, "batch-1"}} =
               Owners.exposure_delivery(payload,
                 acquire_session_lock_fn: acquire,
                 journal_fn: fn _t, _e -> :ok end
               )
    end

    test "bgp batches preserve bytes, zero packets, communities, flow_source, and lock order" do
      parent = self()

      later =
        bgp(
          "bgp:b",
          1_700_000_120_000_000_000,
          ~s({"as_path":[64496,64497],"bytes":1500,"packets":0,"bgp_communities":[4259840],"flow_source":"netflow_v9"})
        )

      earlier = bgp("bgp:a", 1_700_000_000_000_000_000, ~s({"as_path":[64496,64497]}))

      assert {:ok, %{keys: ["bgp:a", "bgp:b"]}} =
               Owners.bgp_routing([later, earlier],
                 upsert_fn: fn keys, rows -> send(parent, rows) && {:ok, keys} end
               )

      assert_received [first, second]
      assert first.bytes == 0
      assert first.packets == 4
      assert first.bgp_communities == []
      assert second.bytes == 1500
      assert second.packets == 0
      assert second.bgp_communities == [4_259_840]
      assert second.metadata["flow_source"] == "netflow_v9"

      assert {:error, {:invalid_facts_json, "sr:dev-1"}} =
               Owners.device_snmp_fact(%{device_uid: "sr:dev-1"})

      assert {:error, {:missing_oid, "sr:dev-1"}} =
               Owners.device_snmp_fact(%{device_uid: "sr:dev-1", facts_json: "[]"})

      assert {:error, {:invalid_interface_host_observation, "sr:dev-1"}} =
               Owners.interface_host_observation(%{device_uid: "sr:dev-1", host_ip: "192.0.2.10"})

      assert {:error, {:invalid_signal, "bogus"}} =
               Owners.service_catalog(%{signal: "bogus", service_names: ["svc"]})
    end

    test "trace summary refresh routes to TraceSummaryRefreshHandler" do
      parent = self()
      now_ns = 1_700_000_000_000_000_000

      envelope = %{
        family: 5,
        contract_version: 1,
        idempotency_key: "trace-refresh-1",
        payload: %{
          window_start_ns: now_ns,
          window_end_ns: now_ns + 1_000,
          trace_ids: [],
          reason: "ingest"
        }
      }

      enqueue = fn -> send(parent, :enqueued) && {:ok, :job} end

      assert {:ok, %{family: :trace_summary_refresh, result: %{status: :enqueued}}} =
               Router.route(envelope, handler_opts: [enqueue_fun: enqueue])

      assert_received :enqueued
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

  defp bgp(key, ns, metadata_json) do
    %{
      observation_key: key,
      router_ip: "192.0.2.1",
      peer_ip: "198.51.100.7",
      prefix: "203.0.113.9",
      origin: "netflow",
      observed_at_ns: ns,
      event_count: 4,
      metadata_json: metadata_json
    }
  end

  defp flush_mailbox, do: mailbox()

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
